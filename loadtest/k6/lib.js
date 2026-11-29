// Shared helpers for the Voxplain k6 scripts.
import http from 'k6/http';
import { sleep } from 'k6';
import { Trend, Rate, Counter } from 'k6/metrics';

export const BASE = (__ENV.BASE_URL || 'http://localhost:3000/api').replace(/\/$/, '');
export const TOKEN = __ENV.LOADTEST_TOKEN || '';

// The token lets k6 past the per-IP rate limits (and, if the server opted in
// with LOADTEST_MOCK_TRANSCRIPTION=true, swaps AssemblyAI for a mock so a load
// test does not spend real money). See server/src/middleware/rateLimit.ts.
export const headers = TOKEN ? { 'X-Loadtest-Token': TOKEN } : {};

export const scoringMs = new Trend('scoring_ms', true);
export const scoringErrors = new Rate('scoring_errors');
export const uploadAcceptMs = new Trend('upload_accept_ms', true);
export const uploadE2eMs = new Trend('upload_e2e_ms', true);
export const uploadErrors = new Rate('upload_errors');
export const uploadsQueued = new Counter('uploads_queued');

export const TREND_STATS = ['avg', 'min', 'med', 'p(90)', 'p(95)', 'p(99)', 'max'];

// Realistic writing-studio inputs: a few sentences, varied jargon density.
const SCRIPTS = [
    'Today I will explain how our caching layer reduces latency for returning users. We store rendered pages at the edge and invalidate them when content changes.',
    'Our quarterly EBITDA margin expanded by two hundred basis points, driven by lower customer acquisition cost and improved net revenue retention across enterprise accounts.',
    'The patient presented with tachycardia and mild hypotension, so we started fluids and ordered a troponin to rule out an acute coronary syndrome before discharge.',
    'Let me tell you about the time our team shipped a feature in a weekend. It was messy, it was fun, and we learned a lot about what users actually wanted.',
    'We fine-tuned a DistilBERT classifier on labeled sentences, calibrated its threshold on a held-out set, and blended it with readability heuristics to score clarity.',
];
const DOMAINS = ['tech', 'finance', 'medical', 'general', 'tech'];

export function scoreOnce() {
    const i = Math.floor(Math.random() * SCRIPTS.length);
    const res = http.post(
        `${BASE}/analyze-technicality`,
        JSON.stringify({
            transcriptText: SCRIPTS[i],
            audienceLevel: Math.floor(Math.random() * 4),
            domain: DOMAINS[i],
        }),
        { headers: { ...headers, 'Content-Type': 'application/json' }, tags: { name: 'score' }, timeout: '60s' },
    );
    const ok = res.status === 200 && res.body && res.body.includes('technicalLoadScore');
    scoringErrors.add(!ok);
    if (ok) scoringMs.add(res.timings.duration);
    return ok;
}

/**
 * One upload, measured two ways:
 *   upload_accept_ms — how long the user's POST is held open
 *   upload_e2e_ms    — until the result is in hand (inline: same as accept;
 *                      queued: accept + time waiting/processing in the worker)
 */
export function uploadOnce(audio) {
    const start = Date.now();
    const res = http.post(
        `${BASE}/transcribe`,
        { audio: http.file(audio, 'sample.webm', 'audio/webm') },
        { headers, tags: { name: 'transcribe' }, timeout: '180s' },
    );
    uploadAcceptMs.add(res.timings.duration);

    if (res.status === 200) {
        uploadE2eMs.add(Date.now() - start);
        uploadErrors.add(false);
        return true;
    }
    if (res.status !== 202) {
        uploadErrors.add(true);
        return false;
    }

    uploadsQueued.add(1);
    const { jobId } = res.json();
    for (let i = 0; i < 600; i++) {
        sleep(1);
        const poll = http.get(`${BASE}/jobs/${jobId}`, { headers, tags: { name: 'job_status' } });
        if (poll.status !== 200) continue;
        const status = poll.json('status');
        if (status === 'completed') {
            uploadE2eMs.add(Date.now() - start);
            uploadErrors.add(false);
            return true;
        }
        if (status === 'failed') break;
    }
    uploadErrors.add(true);
    return false;
}
