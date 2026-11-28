// The before/after test: scoring traffic while uploads arrive at the same time.
//
// This is the scenario the queue is for. Without it, every upload runs its
// full pipeline (transcription + ~20 ffmpeg passes) inside the request, so a
// burst of uploads both holds connections open for the whole pipeline and
// competes with the ML service for the same two vCPUs — and scoring p95 for
// everyone else climbs. With it, uploads are accepted in milliseconds and the
// worker processes at most UPLOAD_WORKER_CONCURRENCY at a time.
//
//   # before: UPLOAD_QUEUE=off on the server
//   k6 run -e BASE_URL=... -e LOADTEST_TOKEN=... -e AUDIO=loadtest/fixtures/sample-60s.webm \
//          --summary-export loadtest/results/before.json loadtest/k6/mixed.js
//   # after: UPLOAD_QUEUE=on, worker running
//   k6 run ... --summary-export loadtest/results/after.json loadtest/k6/mixed.js
//   python3 loadtest/compare.py loadtest/results/before.json loadtest/results/after.json
//
// Knobs: SCORE_RATE (req/s, default 5), UPLOAD_RATE (uploads/min, default 30),
// DURATION (default 2m).
import { scoreOnce, uploadOnce, TREND_STATS } from './lib.js';

const audio = open(__ENV.AUDIO || '../fixtures/sample-60s.webm', 'b');
const duration = __ENV.DURATION || '2m';

export const options = {
    summaryTrendStats: TREND_STATS,
    scenarios: {
        scoring: {
            executor: 'constant-arrival-rate',
            exec: 'scoring',
            rate: Number(__ENV.SCORE_RATE || 5),
            timeUnit: '1s',
            duration,
            preAllocatedVUs: 20,
            maxVUs: 100,
        },
        uploads: {
            executor: 'constant-arrival-rate',
            exec: 'uploads',
            rate: Number(__ENV.UPLOAD_RATE || 30),
            timeUnit: '1m',
            duration,
            preAllocatedVUs: 20,
            maxVUs: 200,
            // Let queued jobs finish so e2e numbers include the backlog.
            gracefulStop: '5m',
        },
    },
    thresholds: {
        // Report, don't gate: before/after are expected to differ.
        scoring_ms: ['p(95)<100000'],
        upload_accept_ms: ['p(95)<100000'],
        upload_e2e_ms: ['p(95)<1000000'],
    },
};

export function scoring() {
    scoreOnce();
}

export function uploads() {
    uploadOnce(audio);
}
