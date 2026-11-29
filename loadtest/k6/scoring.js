// Scoring latency on its own: the writing-studio path (Node → Python ML).
//
//   k6 run -e BASE_URL=https://voxplain.com/api -e LOADTEST_TOKEN=... \
//          --summary-export results/scoring.json loadtest/k6/scoring.js
//
// RATE (req/s, default 5) and DURATION (default 2m) are tunable. Push RATE up
// until p95 bends to find the box's knee.
import { scoreOnce, TREND_STATS } from './lib.js';

export const options = {
    summaryTrendStats: TREND_STATS,
    scenarios: {
        scoring: {
            executor: 'constant-arrival-rate',
            rate: Number(__ENV.RATE || 5),
            timeUnit: '1s',
            duration: __ENV.DURATION || '2m',
            preAllocatedVUs: 20,
            maxVUs: 100,
        },
    },
    thresholds: {
        scoring_errors: ['rate<0.01'],
        scoring_ms: ['p(95)<1000'],
    },
};

export default function () {
    scoreOnce();
}
