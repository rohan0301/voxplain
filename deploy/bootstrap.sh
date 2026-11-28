#!/usr/bin/env bash
# One-time migration from "git pull in /home/ubuntu/voxplain" to release dirs.
#
# Run once on the EC2 box as root (SSM Session Manager or SSH):
#
#   sudo bash /home/ubuntu/voxplain/deploy/bootstrap.sh
#
# What it does, in order. Nothing destructive happens until step 6, and if the
# new layout fails its health check, step 7 puts everything back as it was.
#
#   1. Checks the existing systemd units point at /home/ubuntu/voxplain/...
#   2. Installs Redis (localhost only, noeviction — BullMQ requires it)
#   3. Copies state that must outlive releases into /home/ubuntu/voxplain-shared:
#      server/.env, ml/.env, client/.env*, ml/model_distilbert
#   4. Installs the voxplain-worker unit (enabled, but only *required* once
#      UPLOAD_QUEUE=on is set in voxplain-shared/server.env)
#   5. Builds the first release from the currently checked-out commit
#   6. Stops services, moves the checkout to voxplain-repo, and makes
#      /home/ubuntu/voxplain a symlink to the release — so the existing units
#      and nginx config keep working unchanged
#   7. Health-checks; on failure, restores the original directory and restarts
#
# Safe to re-run: it refuses to start if the migration already happened.

set -Eeuo pipefail

APP_USER=${APP_USER:-ubuntu}
APP_ROOT=${APP_ROOT:-/home/ubuntu}
OLD=$APP_ROOT/voxplain
REPO=$APP_ROOT/voxplain-repo
SHARED=$APP_ROOT/voxplain-shared
RELEASES=$APP_ROOT/voxplain-releases

log()  { printf '[bootstrap] %s\n' "$*"; }
fail() { log "ERROR: $*"; exit 1; }

[[ $EUID -eq 0 ]] || fail "run as root"
[[ -L $OLD ]] && fail "$OLD is already a symlink — bootstrap has already run. Use deploy/deploy.sh."
[[ -d $OLD/.git ]] || fail "$OLD is not a git checkout"
[[ -e $REPO ]] && fail "$REPO already exists; move it aside first"

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
git config --global --add safe.directory "$OLD"
git config --global --add safe.directory "$REPO"
SHA=$(git -C "$OLD" rev-parse HEAD)
log "current commit: $SHA"

# ── 1. Existing units ─────────────────────────────────────────────────────
for unit in voxplain-server voxplain-ml; do
    systemctl cat "$unit" >/dev/null 2>&1 || fail "systemd unit $unit not found"
    paths=$(systemctl cat "$unit" | grep -E '^(WorkingDirectory|ExecStart|EnvironmentFile)=' || true)
    log "$unit:"; sed 's/^/    /' <<<"$paths"
    # The migration works by turning $OLD into a symlink, so the units must
    # find their code under $OLD/ (not, say, a copy in /opt).
    grep -q "$OLD/" <<<"$paths" \
        || fail "$unit does not reference $OLD/...; point it there (or adjust this script) first"
done
NODE_BIN=$(command -v node) || fail "node not on root's PATH"

# ── 2. Redis ──────────────────────────────────────────────────────────────
if ! command -v redis-server >/dev/null; then
    log "installing redis-server"
    apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq redis-server
fi
systemctl enable --now redis-server
# Ubuntu's default config already binds 127.0.0.1 with protected-mode on.
# noeviction: BullMQ must never have queue keys silently evicted.
redis-cli CONFIG SET maxmemory 128mb >/dev/null
redis-cli CONFIG SET maxmemory-policy noeviction >/dev/null
redis-cli CONFIG REWRITE >/dev/null
log "redis: $(redis-cli PING)"

# ── 3. Shared state ───────────────────────────────────────────────────────
mkdir -p "$SHARED/client" "$SHARED/uploads" "$SHARED/venvs"
[[ -f $OLD/server/.env ]] || fail "$OLD/server/.env missing"
cp -n "$OLD/server/.env" "$SHARED/server.env"
[[ -f $OLD/ml/.env ]] && cp -n "$OLD/ml/.env" "$SHARED/ml.env"
find "$OLD/client" -maxdepth 1 -name '.env*' ! -name '.env.example' -type f -exec cp -n {} "$SHARED/client/" \;
if [[ -d $OLD/ml/model_distilbert && ! -e $SHARED/model_distilbert ]]; then
    log "copying model weights"
    cp -a "$OLD/ml/model_distilbert" "$SHARED/model_distilbert"
fi
add_env() { grep -qE "^$1=" "$SHARED/server.env" || echo "$1=$2" >> "$SHARED/server.env"; }
add_env REDIS_URL redis://127.0.0.1:6379
add_env UPLOAD_QUEUE off            # flip to "on" after the baseline load test
add_env METRICS_PORT 9464
add_env WORKER_METRICS_PORT 9465
add_env UPLOAD_WORKER_CONCURRENCY 2
chown -R "$APP_USER:$APP_USER" "$SHARED"
chmod 600 "$SHARED"/*.env

# ── 4. Worker unit ────────────────────────────────────────────────────────
sed -e "s|@APP_USER@|$APP_USER|g" -e "s|@APP_ROOT@|$APP_ROOT|g" -e "s|@NODE_BIN@|$NODE_BIN|g" \
    "$SCRIPT_DIR/systemd/voxplain-worker.service" > /etc/systemd/system/voxplain-worker.service
systemctl daemon-reload
systemctl enable voxplain-worker

# ── 5. First release (built from the repo while it is still at $OLD) ─────
mkdir -p /etc/voxplain
[[ -f /etc/voxplain/deploy.conf ]] || cp "$SCRIPT_DIR/deploy.conf.example" /etc/voxplain/deploy.conf
cp "$SCRIPT_DIR/deploy.sh" /tmp/voxplain-deploy.sh
REPO_DIR=$OLD bash /tmp/voxplain-deploy.sh build "$SHA"

# ── 6. Switch layout ──────────────────────────────────────────────────────
log "switching layout (brief downtime while services restart)"
systemctl stop voxplain-worker voxplain-server voxplain-ml || true
mv "$OLD" "$REPO"
ln -sfn "$RELEASES/$SHA" "$OLD"
echo "$SHA" >> "$RELEASES/.history"

# ── 7. Verify, or put everything back ────────────────────────────────────
restore() {
    log "health check failed — restoring the original layout"
    systemctl stop voxplain-worker voxplain-server voxplain-ml || true
    rm -f "$OLD"
    mv "$REPO" "$OLD"
    systemctl disable voxplain-worker || true
    systemctl start voxplain-ml voxplain-server
    log "restored. Nothing else was changed except Redis + $SHARED (both harmless)."
    exit 1
}
systemctl start voxplain-ml voxplain-server
systemctl start voxplain-worker || true
if bash /tmp/voxplain-deploy.sh verify; then
    log "done. Live release: $SHA"
    log "next: commit-push anything to main and the new workflow deploys with auto-rollback"
else
    restore
fi
