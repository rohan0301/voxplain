#!/usr/bin/env bash
# One-time migration from "git pull in /home/ubuntu/voxplain" to release dirs.
#
# Run once on the EC2 box as root (SSM Session Manager or SSH). It builds from
# a fetched commit WITHOUT checking it out in the live directory, so the
# running code is untouched and a failed migration restores exactly it:
#
#   cd /home/ubuntu/voxplain
#   sudo git fetch origin ops/rollback-monitoring-queue
#   sudo bash -c 'git show FETCH_HEAD:deploy/bootstrap.sh > /tmp/voxplain-bootstrap.sh'
#   sudo bash /tmp/voxplain-bootstrap.sh FETCH_HEAD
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

git config --global --add safe.directory "$OLD"
git config --global --add safe.directory "$REPO"
SHA=$(git -C "$OLD" rev-parse --verify "${1:?usage: bootstrap.sh <commit, e.g. FETCH_HEAD>}^{commit}")
log "live checkout: $(git -C "$OLD" rev-parse --short HEAD) (left as is)"
log "building release from: $SHA"

# The deploy tooling comes from the target commit, not the live checkout.
SCRIPT_DIR=$(mktemp -d /tmp/voxplain-bootstrap.XXXXXX)
for f in deploy.sh deploy.conf.example systemd/voxplain-worker.service; do
    mkdir -p "$SCRIPT_DIR/$(dirname "$f")"
    git -C "$OLD" show "$SHA:deploy/$f" > "$SCRIPT_DIR/$f"
done

# ── 0. Disk ───────────────────────────────────────────────────────────────
FREE_MB=$(df -Pm "$APP_ROOT" | awk 'NR==2 {print $4}')
log "free disk: ${FREE_MB} MB"
(( FREE_MB >= 600 )) || fail "need at least 600 MB free to build the first release (have ${FREE_MB} MB)"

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
copy_once() { [[ -e $2 ]] || cp "$1" "$2"; }   # never overwrite shared state on a re-run
copy_once "$OLD/server/.env" "$SHARED/server.env"
[[ -f $OLD/ml/.env ]] && copy_once "$OLD/ml/.env" "$SHARED/ml.env"
for f in "$OLD"/client/.env*; do
    if [[ -f $f && $f != *.example ]]; then copy_once "$f" "$SHARED/client/$(basename "$f")"; fi
done
# Hard-link copies (cp -al): same files, no extra disk. The box's volume is
# small, and the weights + torch venv are ~1.5 GB between them.
if [[ -d $OLD/ml/model_distilbert && ! -e $SHARED/model_distilbert ]]; then
    log "linking model weights into $SHARED"
    cp -al "$OLD/ml/model_distilbert" "$SHARED/model_distilbert"
fi

# Adopt the existing venv for the first release instead of downloading torch
# again: hard-link it to where deploy.sh expects a venv for this exact
# requirements.txt, then install only what is new (prometheus-client, and
# gunicorn if it is missing). The original venv keeps working untouched until
# the switch. Script shebangs inside it point at $OLD/ml/venv/bin/python,
# which still resolves after the switch (through the release symlinks).
REQHASH=$(git -C "$OLD" show "$SHA:ml/requirements.txt" | sha256sum | cut -c1-12)
VENV=$SHARED/venvs/$REQHASH
if [[ -x $OLD/ml/venv/bin/python && ! -f $VENV/.complete ]]; then
    log "adopting existing ML venv as $VENV (hard links)"
    rm -rf "$VENV"
    cp -al "$OLD/ml/venv" "$VENV"
    git -C "$OLD" show "$SHA:ml/requirements.txt" > /tmp/voxplain-requirements.txt
    "$VENV/bin/python" -m pip install --quiet --no-cache-dir -r /tmp/voxplain-requirements.txt
    touch "$VENV/.complete"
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
    log "restored: the original checkout and services are back exactly as they were."
    log "(Redis, $SHARED and the worker unit file remain; all harmless and unused.)"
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
