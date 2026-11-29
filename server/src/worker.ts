/**
 * Upload worker — a separate process from the API (systemd: voxplain-worker).
 *
 * Pulls jobs off the Redis queue and runs the same processAudio() the inline
 * path runs. UPLOAD_WORKER_CONCURRENCY bounds how many recordings are
 * processed at once (default 2 on a 2-vCPU t3.small), which is the whole
 * point: an upload burst becomes queue depth, not CPU starvation for the ML
 * service.
 *
 *   npm run worker            (after npm run build)
 *   npm run dev:worker        (tsx, for local work)
 */
import './lib/worker-env.js';
import fs from 'fs';
import { Worker, type Job } from 'bullmq';
import { processAudio } from './services/transcription.js';
import {
    UPLOAD_QUEUE_NAME,
    workerConnection,
    type UploadJobData,
} from './services/uploadQueue.js';
import { startMetricsServer, uploadJobDuration } from './lib/metrics.js';
import { logger } from './lib/logger.js';
import type { TranscriptionResult } from './types.js';

if (!process.env.REDIS_URL) {
    logger.fatal('REDIS_URL is not set; the upload worker has nothing to consume');
    process.exit(1);
}

const log = logger;

const concurrency = Number(process.env.UPLOAD_WORKER_CONCURRENCY) || 2;
const metricsPort = Number(process.env.WORKER_METRICS_PORT) || 9465;

function removeUpload(filePath: string): void {
    try {
        if (fs.existsSync(filePath)) fs.unlinkSync(filePath);
    } catch (err) {
        log.error({ err, filePath }, 'failed to delete processed upload');
    }
}

async function processJob(job: Job<UploadJobData, TranscriptionResult>): Promise<TranscriptionResult> {
    const { filePath, mockTranscription } = job.data;
    const jobLog = log.child({ jobId: job.id, attempt: job.attemptsMade + 1 });
    jobLog.info({ waitMs: Date.now() - job.timestamp }, 'upload job started');

    try {
        const result = await processAudio(filePath, { mockTranscription });
        removeUpload(filePath);
        return result;
    } catch (err) {
        // Keep the file while a retry is still coming; drop it on the last try.
        const isLastAttempt = job.attemptsMade + 1 >= (job.opts.attempts ?? 1);
        if (isLastAttempt) removeUpload(filePath);
        jobLog.error({ err, isLastAttempt }, 'upload job threw');
        throw err;
    }
}

const worker = new Worker<UploadJobData, TranscriptionResult>(UPLOAD_QUEUE_NAME, processJob, {
    connection: workerConnection(),
    concurrency,
});

function recordTimings(job: Job, outcome: 'completed' | 'failed'): void {
    const { timestamp, processedOn, finishedOn } = job;
    if (processedOn) uploadJobDuration.observe({ phase: 'wait', outcome }, (processedOn - timestamp) / 1000);
    if (processedOn && finishedOn) uploadJobDuration.observe({ phase: 'process', outcome }, (finishedOn - processedOn) / 1000);
    if (finishedOn) uploadJobDuration.observe({ phase: 'total', outcome }, (finishedOn - timestamp) / 1000);
}

worker.on('completed', job => {
    recordTimings(job, 'completed');
    log.info({
        jobId: job.id,
        waitMs: (job.processedOn ?? 0) - job.timestamp,
        processMs: (job.finishedOn ?? 0) - (job.processedOn ?? 0),
    }, 'upload job completed');
});

worker.on('failed', (job, err) => {
    if (job) recordTimings(job, 'failed');
    log.error({ jobId: job?.id, err }, 'upload job failed');
});

worker.on('error', err => log.error({ err }, 'worker error'));

const metricsServer = startMetricsServer(metricsPort);
log.info({ concurrency, metricsPort }, 'upload worker started');

// systemd sends SIGTERM on restart (e.g. during a deploy). close() stops
// taking new jobs and waits for active ones to finish; anything still running
// when systemd's TimeoutStopSec expires is marked stalled and retried by the
// next worker.
async function shutdown(signal: string): Promise<void> {
    log.info({ signal }, 'worker shutting down; finishing active jobs');
    await worker.close();
    metricsServer.close();
    process.exit(0);
}
process.on('SIGTERM', () => void shutdown('SIGTERM'));
process.on('SIGINT', () => void shutdown('SIGINT'));
