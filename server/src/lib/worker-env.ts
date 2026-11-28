/**
 * Imported first by worker.ts (ESM evaluates imports in order), so logger.ts
 * and metrics.ts — which read SERVICE_NAME at import time — label the
 * worker's logs and metrics as the worker, not the API.
 */
import 'dotenv/config';

process.env.SERVICE_NAME ||= 'voxplain-worker';
