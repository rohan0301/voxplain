/**
 * Structured (JSON) logging.
 *
 * Every line is one JSON object, so journald, CloudWatch Logs Insights, or
 * `jq` can filter and aggregate on fields instead of grepping prose:
 *
 *   journalctl -u voxplain-server -o cat | jq 'select(.msg=="request completed") | .responseTime'
 *
 * Set LOG_PRETTY=1 locally for human-readable output (needs the pino-pretty
 * dev dependency). LOG_LEVEL controls verbosity (default "info").
 */
import { pino, type LoggerOptions } from 'pino';
import { RELEASE } from './release.js';

const options: LoggerOptions = {
    level: process.env.LOG_LEVEL || 'info',
    base: {
        service: process.env.SERVICE_NAME || 'voxplain-server',
        // Git SHA of the active release (see release.ts), so a log line can
        // always be tied back to the code that wrote it.
        release: RELEASE,
    },
    timestamp: pino.stdTimeFunctions.isoTime,
    // Never log credentials, even by accident.
    redact: ['req.headers.authorization', 'req.headers.cookie', 'req.headers["x-loadtest-token"]'],
};

if (process.env.LOG_PRETTY === '1') {
    options.transport = { target: 'pino-pretty', options: { colorize: true } };
}

export const logger = pino(options);
