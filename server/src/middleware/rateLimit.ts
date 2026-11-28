import { timingSafeEqual } from 'crypto';
import type { Request } from 'express';
import rateLimit from 'express-rate-limit';

/**
 * Load tests need to exceed the limits below by design, so a request carrying
 * `X-Loadtest-Token: $LOADTEST_TOKEN` skips them. Unset (the default) means no
 * request can skip — leave it unset except while a test is running.
 */
export function isLoadtestRequest(req: Request): boolean {
    const expected = process.env.LOADTEST_TOKEN;
    const given = req.headers['x-loadtest-token'];
    if (!expected || expected.length < 16 || typeof given !== 'string') return false;
    const a = Buffer.from(given);
    const b = Buffer.from(expected);
    return a.length === b.length && timingSafeEqual(a, b);
}

/**
 * A load-test request also gets mock transcription, but only if the server
 * opted in separately with LOADTEST_MOCK_TRANSCRIPTION=true — so a leaked
 * token can skip rate limits but cannot make production return fake results
 * unless someone deliberately turned that on.
 */
export const useMockTranscription = (req: Request): boolean =>
    isLoadtestRequest(req) && process.env.LOADTEST_MOCK_TRANSCRIPTION === 'true';

/**
 * The app is public and account-free, so every compute endpoint is reachable by
 * anyone who knows the URL. These limits exist so that a scraper or a bad actor
 * can't drain the AssemblyAI balance or peg the free-tier CPU.
 *
 * Keyed by IP. That's imperfect — a shared NAT counts as one caller — but
 * without accounts there is no better key, and the limits are loose enough that
 * a normal user will never see them.
 */

const jsonLimitHandler = (retryAfterHint: string) =>
    (_req: any, res: any) => {
        res.status(429).json({
            error: `Too many requests. Please try again in ${retryAfterHint}.`,
        });
    };

/**
 * Transcription calls a metered third-party API and is the only endpoint here
 * that costs real money per request. Keep this tight.
 */
export const transcribeLimiter = rateLimit({
    windowMs: 60 * 60 * 1000, // 1 hour
    limit: 10,
    standardHeaders: 'draft-7',
    legacyHeaders: false,
    skip: isLoadtestRequest,
    handler: jsonLimitHandler('an hour'),
});

/**
 * Analysis is CPU-bound on our own boxes, not billed per call, so this is about
 * keeping the free tier responsive. The writing studio analyses on demand, so
 * a real session can legitimately fire a few dozen of these.
 */
export const analyzeLimiter = rateLimit({
    windowMs: 15 * 60 * 1000, // 15 minutes
    limit: 100,
    standardHeaders: 'draft-7',
    legacyHeaders: false,
    skip: isLoadtestRequest,
    handler: jsonLimitHandler('a few minutes'),
});

/**
 * Labels are anonymous now that sign-in is gone, so this is the only thing
 * standing between the training table and someone scripting junk rows into it.
 * Generous enough for genuine bulk labeling of a long transcript.
 */
export const labelsLimiter = rateLimit({
    windowMs: 60 * 60 * 1000, // 1 hour
    limit: 200,
    standardHeaders: 'draft-7',
    legacyHeaders: false,
    skip: isLoadtestRequest,
    handler: jsonLimitHandler('an hour'),
});

/**
 * Polling a queued upload. The client polls every ~1.5s while a job runs, so
 * this is sized for a few long recordings in a row, not for abuse.
 */
export const jobStatusLimiter = rateLimit({
    windowMs: 15 * 60 * 1000,
    limit: 1500,
    standardHeaders: 'draft-7',
    legacyHeaders: false,
    skip: isLoadtestRequest,
    handler: jsonLimitHandler('a few minutes'),
});
