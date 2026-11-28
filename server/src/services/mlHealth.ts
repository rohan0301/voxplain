/**
 * Liveness tracking for the Python ML service.
 *
 * Without this, the only way to learn that the ML service is down is to have a
 * user's analysis request fail against it, and the failure is invisible: the
 * request path catches the error and quietly returns a heuristic-only score on
 * a different scale. The service is one systemd unit on one EC2 box, so this
 * is a routine state, not an edge case.
 *
 * Polling lets the request path know the mode *before* it answers, and lets
 * "the service is down" be told apart from "the model is switched off", which
 * are different problems with different fixes.
 */

export type MlDegradation =
    | 'ml_service_unreachable'   // no answer from /health
    | 'model_disabled'           // service is up, LOAD_BERT_MODEL is false
    | 'model_failed_to_load';    // service is up, meant to load, didn't

export interface MlStatus {
    /** /health answered on the last poll. */
    reachable: boolean;
    /** The service is configured to load the model (LOAD_BERT_MODEL). */
    modelEnabled: boolean;
    /** Weights are in memory and /predict will answer. */
    modelLoaded: boolean;
    /** ms since epoch of the last completed poll, null before the first. */
    lastCheckedAt: number | null;
    /** Why the ML half is not fully available, empty when it is. */
    degraded: MlDegradation[];
}

import { mlCallDuration } from '../lib/metrics.js';

const POLL_INTERVAL_MS = 60_000;
const POLL_TIMEOUT_MS = 5_000;
// A hung ML service used to hang the user's request with it, with no upper
// bound. Every request-path call now gives up after this long and degrades.
const ML_REQUEST_TIMEOUT_MS = Number(process.env.ML_TIMEOUT_MS) || 15_000;

export const mlServiceUrl = (): string =>
    process.env.ML_SERVICE_URL || 'http://localhost:8000';

/**
 * POST JSON to the ML service, timed into voxplain_ml_call_duration_seconds.
 *
 * Every request-path call to the ML service goes through here, so the
 * dashboard can show how much of a scoring request's latency is spent
 * waiting on Python versus in Node.
 */
export async function mlPost(endpoint: string, body: unknown): Promise<Response> {
    const end = mlCallDuration.startTimer({ endpoint });
    try {
        const response = await fetch(`${mlServiceUrl()}${endpoint}`, {
            method: 'POST',
            headers: { 'Content-Type': 'application/json' },
            body: JSON.stringify(body),
            signal: AbortSignal.timeout(ML_REQUEST_TIMEOUT_MS),
        });
        end({ outcome: String(response.status) });
        return response;
    } catch (err) {
        end({ outcome: (err as Error)?.name === 'TimeoutError' ? 'timeout' : 'error' });
        throw err;
    }
}

/**
 * Live check, not the cached poll: used by /health/ready, which the deploy
 * script calls seconds after a restart — long before the next 60s poll.
 */
export async function checkMlNow(): Promise<MlStatus> {
    await pollOnce();
    return status;
}

let status: MlStatus = {
    reachable: false,
    modelEnabled: false,
    modelLoaded: false,
    lastCheckedAt: null,
    degraded: ['ml_service_unreachable'],
};

export const getMlStatus = (): MlStatus => status;

/**
 * A request that just reached the ML service tells us more, and more recently,
 * than the poll does. Same for one that just failed against it.
 */
export const noteMlReachable = (reachable: boolean): void => {
    if (status.reachable === reachable) return;
    status = buildStatus(reachable, status.modelEnabled, status.modelLoaded);
};

function buildStatus(reachable: boolean, modelEnabled: boolean, modelLoaded: boolean): MlStatus {
    const degraded: MlDegradation[] = [];
    if (!reachable) {
        degraded.push('ml_service_unreachable');
    } else if (!modelEnabled) {
        degraded.push('model_disabled');
    } else if (!modelLoaded) {
        degraded.push('model_failed_to_load');
    }
    return {
        reachable,
        modelEnabled,
        modelLoaded,
        lastCheckedAt: Date.now(),
        degraded,
    };
}

async function pollOnce(): Promise<void> {
    try {
        const response = await fetch(`${mlServiceUrl()}/health`, {
            signal: AbortSignal.timeout(POLL_TIMEOUT_MS),
        });
        if (!response.ok) {
            status = buildStatus(false, false, false);
            return;
        }
        const body = await response.json() as {
            status?: string;
            model_loaded?: boolean;
            // Added alongside this change; older deploys of the ML service do
            // not send it. Absent means "we cannot tell", and the safe read of
            // that is "not enabled" — it keeps us from claiming a model is
            // available when nothing has said so.
            model_enabled?: boolean;
        };
        status = buildStatus(true, body.model_enabled ?? false, body.model_loaded ?? false);
    } catch {
        status = buildStatus(false, false, false);
    }
}

let timer: NodeJS.Timeout | null = null;

/** Poll immediately, then every 60s. Safe to call once at startup. */
export function startMlHealthPolling(): void {
    if (timer) return;
    void pollOnce();
    timer = setInterval(() => { void pollOnce(); }, POLL_INTERVAL_MS);
    // Do not hold the process open on this alone.
    timer.unref?.();
}

export function stopMlHealthPolling(): void {
    if (!timer) return;
    clearInterval(timer);
    timer = null;
}


/**
 * Whether the model's sentence scores are allowed to affect the blended score.
 *
 * Deliberately opt-in and off by default. The model that exists today was
 * trained on data that is 95% synthetic and predicts "clear" for almost
 * everything; letting it move user-visible scores before it has beaten the
 * heuristic on human labels would make the product worse in a way nobody
 * would notice. The endpoint is wired and exercised; the weight is not.
 *
 * Flip MODEL_SCORING=on only after `eval_compare.py --test-file
 * data/test_human.jsonl` passes on real labels (plan §1.5 and Phase 2).
 */
export const modelScoringEnabled = (): boolean =>
    ['1', 'true', 'yes', 'on'].includes(
        (process.env.MODEL_SCORING ?? '').trim().toLowerCase()
    );

export interface SentenceScore {
    sentence: string;
    p_confusing: number;
    prediction: string;
}

export interface SentenceScores {
    documentScore: number;
    worst: SentenceScore[];
    modelVersion: string | null;
}

/**
 * Per-sentence model scores for a passage, or null if the model is not
 * serving. Never throws: a model that is down must degrade to the heuristic,
 * not fail the request.
 */
export async function fetchSentenceScores(
    text: string,
    audienceLevel: number,
    domain: string,
): Promise<SentenceScores | null> {
    try {
        const response = await mlPost('/analyze/sentences', {
            text, audience_level: audienceLevel, domain,
        });

        // 503 is the documented "model not loaded" answer, not an outage: the
        // service itself is up, so do not mark it unreachable.
        if (response.status === 503) return null;
        if (!response.ok) {
            noteMlReachable(false);
            return null;
        }

        noteMlReachable(true);
        const body = await response.json() as {
            document_score?: number;
            worst?: SentenceScore[];
            model_version?: string | null;
        };
        if (typeof body.document_score !== 'number') return null;

        return {
            documentScore: body.document_score,
            worst: body.worst ?? [],
            modelVersion: body.model_version ?? null,
        };
    } catch (err) {
        console.warn('Sentence scoring failed:', err);
        noteMlReachable(false);
        return null;
    }
}
