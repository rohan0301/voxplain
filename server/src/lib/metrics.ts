/**
 * Prometheus metrics.
 *
 * Histograms, not averages: latency is reported as buckets so Prometheus can
 * compute any percentile after the fact, e.g. p95 scoring latency over 5m:
 *
 *   histogram_quantile(0.95,
 *     sum by (le) (rate(voxplain_scoring_duration_seconds_bucket[5m])))
 *
 * /metrics is served on a separate loopback-only port — see
 * startMetricsServer() for why.
 */
import http from 'http';
import type { NextFunction, Request, Response } from 'express';
import client from 'prom-client';

export const registry = new client.Registry();
registry.setDefaultLabels({ service: process.env.SERVICE_NAME || 'voxplain-server' });

// Process CPU, memory, event-loop lag, GC — free and very useful when a
// load test makes the box fall over.
client.collectDefaultMetrics({ register: registry });

// Buckets span 5ms → 2min: scoring lives at the bottom, transcription at the top.
const LATENCY_BUCKETS = [0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10, 30, 60, 120];

export const httpRequestDuration = new client.Histogram({
    name: 'voxplain_http_request_duration_seconds',
    help: 'HTTP request latency by route template, method and status code',
    labelNames: ['method', 'route', 'status'] as const,
    buckets: LATENCY_BUCKETS,
    registers: [registry],
});

export const scoringDuration = new client.Histogram({
    name: 'voxplain_scoring_duration_seconds',
    help: 'End-to-end time to score a transcript for one audience (heuristic + ML signals)',
    labelNames: ['mode'] as const,
    buckets: LATENCY_BUCKETS,
    registers: [registry],
});

export const mlCallDuration = new client.Histogram({
    name: 'voxplain_ml_call_duration_seconds',
    help: 'Latency of calls from the Node server to the Python ML service',
    labelNames: ['endpoint', 'outcome'] as const,
    buckets: LATENCY_BUCKETS,
    registers: [registry],
});

export const transcriptionStageDuration = new client.Histogram({
    name: 'voxplain_transcription_stage_duration_seconds',
    help: 'Time spent in each stage of processing an uploaded recording',
    labelNames: ['stage'] as const,
    buckets: LATENCY_BUCKETS,
    registers: [registry],
});

export const uploadJobDuration = new client.Histogram({
    name: 'voxplain_upload_job_duration_seconds',
    help: 'Upload job timings: wait = queued→started, process = started→finished, total = queued→finished',
    labelNames: ['phase', 'outcome'] as const,
    buckets: LATENCY_BUCKETS,
    registers: [registry],
});

export const uploadQueueDepth = new client.Gauge({
    name: 'voxplain_upload_queue_jobs',
    help: 'Upload jobs by state (sampled at scrape time)',
    labelNames: ['state'] as const,
    registers: [registry],
});

/** Record wall-clock seconds for an async operation into a histogram. */
export async function timed<T>(
    histogram: client.Histogram<string>,
    labels: Record<string, string>,
    fn: () => Promise<T>,
): Promise<T> {
    const end = histogram.startTimer(labels);
    try {
        return await fn();
    } finally {
        end();
    }
}

/**
 * Per-request latency. Labels use the *route template* (`/api/jobs/:id`), not
 * the raw URL, so job IDs cannot blow up label cardinality.
 */
export function httpMetricsMiddleware(req: Request, res: Response, next: NextFunction): void {
    const end = httpRequestDuration.startTimer();
    res.on('finish', () => {
        const route = req.route?.path
            ? `${req.baseUrl}${String(req.route.path)}`
            : 'unmatched';
        end({ method: req.method, route, status: String(res.statusCode) });
    });
    next();
}

/** Register a hook that refreshes gauges right before each scrape. */
const beforeScrape: Array<() => Promise<void>> = [];
export const onScrape = (fn: () => Promise<void>): void => { beforeScrape.push(fn); };

/**
 * Serve /metrics on its own port, bound to 127.0.0.1.
 *
 * Not on the main app port: nginx proxies public traffic to the app over
 * loopback, so "is the caller local?" cannot tell Prometheus apart from the
 * internet there. A separate loopback-only listener can. Prometheus (on the
 * box, or through an SSM port-forward) is the only thing that can reach it.
 */
export function startMetricsServer(port: number, host = '127.0.0.1'): http.Server {
    const server = http.createServer(async (req, res) => {
        if (req.url !== '/metrics') {
            res.statusCode = 404;
            res.end();
            return;
        }
        try {
            await Promise.allSettled(beforeScrape.map(fn => fn()));
            res.setHeader('Content-Type', registry.contentType);
            res.end(await registry.metrics());
        } catch (err) {
            res.statusCode = 500;
            res.end(String(err));
        }
    });
    server.listen(port, host);
    return server;
}
