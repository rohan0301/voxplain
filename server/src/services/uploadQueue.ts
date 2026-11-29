/**
 * Upload processing queue (Redis + BullMQ).
 *
 * Before: POST /api/transcribe held the HTTP connection open for the whole
 * pipeline — AssemblyAI round-trip plus ~20 ffmpeg passes — so a long
 * recording could outlive nginx's proxy timeout, and N concurrent uploads
 * meant N unbounded ffmpeg pipelines fighting the ML service for two vCPUs.
 *
 * After: the API stores the file, enqueues a job and answers 202 in
 * milliseconds. A separate worker process (src/worker.ts, its own systemd
 * unit) drains the queue with a fixed concurrency, so upload bursts turn into
 * queue depth instead of CPU contention, and a crash in processing cannot
 * take the API down with it. Jobs survive deploys and restarts because they
 * live in Redis, and a job whose worker died mid-run is retried.
 *
 * Off unless UPLOAD_QUEUE=on and REDIS_URL is set. Off means the original
 * inline path, unchanged — which is also what the "before" load test runs.
 */
import { randomUUID } from 'crypto';
import { Queue, type ConnectionOptions, type JobsOptions } from 'bullmq';
import type { TranscriptionResult } from '../types.js';
import { onScrape, uploadQueueDepth } from '../lib/metrics.js';
import { logger } from '../lib/logger.js';

export const UPLOAD_QUEUE_NAME = 'voxplain-uploads';

export interface UploadJobData {
    filePath: string;
    originalName: string;
    mockTranscription: boolean;
}

export type UploadJobStatus =
    | { status: 'queued'; jobId: string; waiting: number }
    | { status: 'processing'; jobId: string }
    | { status: 'completed'; jobId: string; result: TranscriptionResult }
    | { status: 'failed'; jobId: string; error: string };

const truthy = (v: string | undefined) =>
    ['1', 'true', 'yes', 'on'].includes((v ?? '').trim().toLowerCase());

export const uploadQueueEnabled = (): boolean =>
    truthy(process.env.UPLOAD_QUEUE) && Boolean(process.env.REDIS_URL);

/** Connection for the worker: BullMQ requires maxRetriesPerRequest null there. */
export const workerConnection = (): ConnectionOptions => ({
    url: process.env.REDIS_URL!,
    maxRetriesPerRequest: null,
});

export const JOB_OPTIONS: JobsOptions = {
    // A second attempt covers a worker that died mid-job (deploy, OOM).
    attempts: 2,
    backoff: { type: 'exponential', delay: 5_000 },
    // Results hold transcripts. Keep them only as long as the client needs to
    // collect them, then let Redis forget.
    removeOnComplete: { age: 60 * 60 },
    removeOnFail: { age: 24 * 60 * 60 },
};

let queue: Queue | null = null;

export function getUploadQueue(): Queue {
    if (!queue) {
        queue = new Queue(UPLOAD_QUEUE_NAME, {
            connection: {
                url: process.env.REDIS_URL!,
                // Producer side: fail fast when Redis is down so the API can
                // fall back to inline processing instead of hanging.
                enableOfflineQueue: false,
                maxRetriesPerRequest: 1,
            },
        });
        queue.on('error', err => logger.warn({ err }, 'upload queue connection error'));
        onScrape(refreshQueueGauges);
    }
    return queue;
}

async function refreshQueueGauges(): Promise<void> {
    if (!queue) return;
    const counts = await queue.getJobCounts('waiting', 'active', 'delayed', 'failed', 'completed');
    for (const [state, n] of Object.entries(counts)) {
        uploadQueueDepth.set({ state }, n);
    }
}

/** Enqueue an upload. Job IDs are random UUIDs: without accounts, the ID is the only capability to read a result. */
export async function enqueueUpload(data: UploadJobData): Promise<string> {
    const jobId = randomUUID();
    await getUploadQueue().add('transcribe', data, { ...JOB_OPTIONS, jobId });
    return jobId;
}

export async function getUploadJobStatus(jobId: string): Promise<UploadJobStatus | null> {
    const job = await getUploadQueue().getJob(jobId);
    if (!job) return null;

    const state = await job.getState();
    switch (state) {
        case 'completed':
            return { status: 'completed', jobId, result: job.returnvalue as TranscriptionResult };
        case 'failed':
            return { status: 'failed', jobId, error: job.failedReason || 'Processing failed' };
        case 'active':
            return { status: 'processing', jobId };
        default:
            // waiting, delayed (between retries), prioritized, unknown
            return {
                status: 'queued',
                jobId,
                waiting: await getUploadQueue().getWaitingCount(),
            };
    }
}

/** Redis round-trip with a deadline, for /health/ready. */
export async function checkQueueHealth(timeoutMs = 2_000): Promise<{ ok: boolean; waiting?: number; error?: string }> {
    try {
        const counts = await Promise.race([
            getUploadQueue().getJobCounts('waiting', 'active'),
            new Promise<never>((_, reject) =>
                setTimeout(() => reject(new Error('redis timeout')), timeoutMs)
            ),
        ]);
        return { ok: true, waiting: counts.waiting ?? 0 };
    } catch (err) {
        return { ok: false, error: (err as Error).message };
    }
}
