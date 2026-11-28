/**
 * Which release is this process running?
 *
 * deploy/deploy.sh writes the git SHA into server/REVISION inside each release
 * directory. Reading it here (rather than relying only on an env var) means
 * the answer follows the code on disk: the shared .env cannot say which of
 * several releases is active, but the release directory itself can.
 */
import fs from 'fs';
import path from 'path';
import { fileURLToPath } from 'url';

function readRevision(): string | null {
    // dist/lib/release.js and src/lib/release.ts are both two levels below server/.
    const here = path.dirname(fileURLToPath(import.meta.url));
    try {
        return fs.readFileSync(path.resolve(here, '../../REVISION'), 'utf8').trim() || null;
    } catch {
        return null;
    }
}

export const RELEASE: string = process.env.RELEASE_SHA || readRevision() || 'dev';
