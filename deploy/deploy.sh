#!/usr/bin/env bash
# Voxplain release-based deploy with automatic rollback.
#
# Runs on the EC2 box as root (GitHub Actions invokes it through SSM).
#
#   deploy.sh deploy <sha>    build <sha> into its own release dir, switch to
#                             it, health-check, and roll back automatically if
#                             the check fails
#   deploy.sh rollback [sha]  switch back to the previous release (or <sha>)
#   deploy.sh verify          run the health check against the live release
#   deploy.sh build <sha>     build a release without switching (bootstrap uses this)
#   deploy.sh status          show current / previous / kept releases
#
# Layout (paths overridable in /etc/voxplain/deploy.conf):
#
#   /home/ubuntu/voxplain            -> symlink to the live release; systemd
#                                       units and nginx keep pointing here
#   /home/ubuntu/voxplain-releases/<sha>/   one fully built release each
#   /home/ubuntu/voxplain-shared/    state that outlives releases: .env files,
#                                    model weights, uploads, Python venvs
#   /home/ubuntu/voxplain-repo/      git clone used only to fetch + archive
#
# Why releases instead of `git pull` in place: the old release stays on disk
# fully built, so rolling back is a symlink swap + restart (seconds), not a
# rebuild, and a failed build never touches what is serving traffic.
#
# Exit codes: 0 ok · 1 build failed (nothing changed) · 3 unhealthy, rolled
# back successfully · 4 unhealthy AND rollback failed (needs a human).

set -Eeuo pipefail

# ── Config ────────────────────────────────────────────────────────────────
# Each value can be overridden by the environment or /etc/voxplain/deploy.conf.
APP_USER=${APP_USER:-ubuntu}
APP_ROOT=${APP_ROOT:-/home/ubuntu}
KEEP_RELEASES=${KEEP_RELEASES:-3}
SERVER_PORT=${SERVER_PORT:-3000}
ML_PORT=${ML_PORT:-8000}
WORKER_METRICS_PORT=${WORKER_METRICS_PORT:-9465}
SERVICES_ML=${SERVICES_ML:-voxplain-ml}
SERVICES_SERVER=${SERVICES_SERVER:-voxplain-server}
SERVICES_WORKER=${SERVICES_WORKER:-voxplain-worker}
HEALTH_TIMEOUT=${HEALTH_TIMEOUT:-240}   # model load is slow on a t3.small
SOAK_SECONDS=${SOAK_SECONDS:-20}        # stay healthy this long after first passing, to catch crash loops
DEPLOY_BRANCH=${DEPLOY_BRANCH:-main}
PYTHON_BIN=${PYTHON_BIN:-python3}
# Refuse to start a build below this much free disk (MB). A build that fills
# the disk halfway through can take the *running* release down with it (logs,
# uploads, Redis all need space), which is worse than not deploying.
MIN_FREE_MB=${MIN_FREE_MB:-500}
DEPLOY_CONF=${DEPLOY_CONF:-/etc/voxplain/deploy.conf}

# shellcheck disable=SC1090
[[ -f $DEPLOY_CONF ]] && source "$DEPLOY_CONF"

CURRENT_LINK=${CURRENT_LINK:-$APP_ROOT/voxplain}
RELEASES_DIR=${RELEASES_DIR:-$APP_ROOT/voxplain-releases}
SHARED_DIR=${SHARED_DIR:-$APP_ROOT/voxplain-shared}
REPO_DIR=${REPO_DIR:-$APP_ROOT/voxplain-repo}
HISTORY_FILE=$RELEASES_DIR/.history
LOG_DIR=$RELEASES_DIR/.logs

export HOME=${HOME:-/root}

# ── Helpers ───────────────────────────────────────────────────────────────
log()  { printf '[deploy %s] %s\n' "$(date -u +%H:%M:%S)" "$*"; }
fail() { log "ERROR: $*"; exit 1; }

current_release() {
    [[ -L $CURRENT_LINK ]] || return 0
    basename "$(readlink -f "$CURRENT_LINK")"
}

# Releases that were live, oldest first. Only releases that passed the health
# check are recorded, so "previous" is always one known to have worked.
history_push() { mkdir -p "$RELEASES_DIR"; echo "$1" >> "$HISTORY_FILE"; }
previous_release() {
    local cur i sha entries=()
    cur=$(current_release)
    [[ -f $HISTORY_FILE ]] || return 0
    mapfile -t entries < "$HISTORY_FILE"
    # Last entry that is not the current release and still exists on disk.
    for (( i = ${#entries[@]} - 1; i >= 0; i-- )); do
        sha=${entries[i]}
        if [[ -n $sha && $sha != "$cur" && -f $RELEASES_DIR/$sha/.build-complete ]]; then
            echo "$sha"
            return 0
        fi
    done
    return 0
}

unit_exists() { systemctl list-unit-files "$1.service" --no-legend 2>/dev/null | grep -q "^$1.service"; }
unit_enabled() { systemctl is-enabled --quiet "$1" 2>/dev/null; }

env_value() {  # env_value <file> <KEY> → value or empty
    [[ -f $1 ]] || return 0
    grep -E "^[[:space:]]*$2=" "$1" | tail -n1 | cut -d= -f2- | tr -d '"'"'"' \r' || true
}

queue_enabled() {
    local v; v=$(env_value "$SHARED_DIR/server.env" UPLOAD_QUEUE | tr '[:upper:]' '[:lower:]')
    [[ $v =~ ^(1|true|yes|on)$ ]]
}

worker_required() { queue_enabled && unit_exists "$SERVICES_WORKER"; }

# ── Build ─────────────────────────────────────────────────────────────────
link_shared() {  # link_shared <release-dir>
    local rel=$1
    ln -sfn "$SHARED_DIR/server.env" "$rel/server/.env"
    [[ -f $SHARED_DIR/ml.env ]] && ln -sfn "$SHARED_DIR/ml.env" "$rel/ml/.env"
    [[ -d $SHARED_DIR/model_distilbert ]] && ln -sfn "$SHARED_DIR/model_distilbert" "$rel/ml/model_distilbert"
    mkdir -p "$SHARED_DIR/uploads"
    rm -rf "$rel/server/uploads"
    ln -sfn "$SHARED_DIR/uploads" "$rel/server/uploads"
    # Client build-time env (VITE_API_URL etc.). Copied, not linked: Vite reads
    # it once at build time and the release should record what it was built with.
    if [[ -d $SHARED_DIR/client ]]; then
        find "$SHARED_DIR/client" -maxdepth 1 -name '.env*' -type f -exec cp {} "$rel/client/" \;
    fi
}

build_release() {  # build_release <sha>  → prints nothing; release lands in $RELEASES_DIR/<sha>
    local sha=$1 rel=$RELEASES_DIR/$1 tmp=$RELEASES_DIR/.tmp-$1
    local buildlog=$LOG_DIR/$sha.log

    if [[ -f $rel/.build-complete ]]; then
        log "release $sha already built; reusing it"
        return 0
    fi

    mkdir -p "$RELEASES_DIR" "$LOG_DIR"
    chmod 755 "$RELEASES_DIR"
    local free_mb; free_mb=$(df -Pm "$RELEASES_DIR" | awk 'NR==2 {print $4}')
    if (( free_mb < MIN_FREE_MB )); then
        fail "only ${free_mb} MB free on disk (need ${MIN_FREE_MB}); not building. Free space or grow the volume."
    fi
    rm -rf "$tmp" "$rel"
    mkdir -p "$tmp"
    : > "$buildlog"
    log "building $sha (full log: $buildlog)"

    # Run a build step; on failure show its tail instead of 24 KB of npm noise.
    step() {
        local name=$1; shift
        log "  · $name"
        if ! "$@" >>"$buildlog" 2>&1; then
            log "  ✗ $name failed — last 40 lines:"
            tail -n 40 "$buildlog" | sed 's/^/      /'
            rm -rf "$tmp"
            fail "build of $sha failed at: $name (live release untouched)"
        fi
    }

    step "export source"  bash -c "set -o pipefail; git -C '$REPO_DIR' archive '$sha' | tar -x -C '$tmp'"
    echo "$sha" > "$tmp/REVISION"
    cp "$tmp/REVISION" "$tmp/server/REVISION"
    cp "$tmp/REVISION" "$tmp/ml/REVISION"
    link_shared "$tmp"

    # Client: only dist/ is served, so drop node_modules afterwards (~200 MB).
    step "client: npm ci"    bash -c "cd '$tmp/client' && npm ci --no-audit --no-fund"
    step "client: build"     bash -c "cd '$tmp/client' && npm run build"
    rm -rf "$tmp/client/node_modules"

    # Server: reuse the live release's node_modules when the lockfile is
    # byte-identical, which skips a ~1 min install on most deploys. Hard links
    # (cp -al): nothing writes into node_modules after install, and a full
    # copy per release would cost ~190 MB of a small disk each time.
    local cur; cur=$(current_release)
    if [[ -n $cur && -d $RELEASES_DIR/$cur/server/node_modules ]] \
        && cmp -s "$RELEASES_DIR/$cur/server/package-lock.json" "$tmp/server/package-lock.json"; then
        step "server: reuse node_modules from $cur" cp -al "$RELEASES_DIR/$cur/server/node_modules" "$tmp/server/"
    else
        step "server: npm ci"  bash -c "cd '$tmp/server' && npm ci --no-audit --no-fund"
    fi
    step "server: build"     bash -c "cd '$tmp/server' && npm run build"

    # ML: one venv per distinct requirements.txt, shared between releases.
    # torch alone is ~700 MB, so building one per release would fill the disk,
    # and sharing a single mutable venv would let a new deploy break the old
    # release we might need to roll back to.
    local reqhash venv
    reqhash=$(sha256sum "$tmp/ml/requirements.txt" | cut -c1-12)
    venv=$SHARED_DIR/venvs/$reqhash
    if [[ ! -f $venv/.complete ]]; then
        # A fresh venv means a full torch install (~1.3 GB on disk).
        local venv_free; venv_free=$(df -Pm "$SHARED_DIR" | awk 'NR==2 {print $4}')
        if (( venv_free < 1500 )); then
            rm -rf "$tmp"
            fail "requirements.txt changed, so a new ML venv (~1.3 GB) is needed, but only ${venv_free} MB is free. Grow the volume or free space."
        fi
        rm -rf "$venv"
        mkdir -p "$SHARED_DIR/venvs"
        # `python -m pip`, not bin/pip: pip's script shebang hard-codes the
        # path the venv was created at, python -m pip works from anywhere.
        # --no-cache-dir: the wheel cache would otherwise keep a second copy
        # of torch (~700 MB) on a small disk.
        step "ml: create venv $reqhash"  "$PYTHON_BIN" -m venv "$venv"
        step "ml: pip install -r"        "$venv/bin/python" -m pip install --quiet --no-cache-dir -r "$tmp/ml/requirements.txt"
        touch "$venv/.complete"
    else
        log "  · ml: reusing venv $reqhash"
    fi
    ln -sfn "$venv" "$tmp/ml/venv"

    chown -R "$APP_USER:$APP_USER" "$tmp" "$SHARED_DIR"
    touch "$tmp/.build-complete"
    mv "$tmp" "$rel"
    log "built $sha"
}

# ── Switch ────────────────────────────────────────────────────────────────
switch_to() {  # switch_to <sha>: atomic symlink swap, then restart services
    local sha=$1
    [[ -f $RELEASES_DIR/$sha/.build-complete ]] || fail "release $sha is not built"
    if [[ -e $CURRENT_LINK && ! -L $CURRENT_LINK ]]; then
        fail "$CURRENT_LINK is a real directory, not a symlink — run deploy/bootstrap.sh once first"
    fi
    # ln + mv -T is atomic: there is never a moment with no 'voxplain' link.
    ln -sfn "$RELEASES_DIR/$sha" "$CURRENT_LINK.next"
    mv -Tf "$CURRENT_LINK.next" "$CURRENT_LINK"
    log "switched $CURRENT_LINK -> $sha"
    restart_services
}

restart_services() {
    # ML first: the server's readiness check depends on it.
    systemctl restart "$SERVICES_ML"
    systemctl restart "$SERVICES_SERVER"
    if unit_enabled "$SERVICES_WORKER"; then
        # Graceful: the worker finishes in-flight jobs on SIGTERM (TimeoutStopSec
        # in the unit bounds that); anything cut off is retried from Redis.
        systemctl restart "$SERVICES_WORKER"
    fi
}

# ── Health check ──────────────────────────────────────────────────────────
SMOKE_BODY='{"transcriptText":"Today I will explain how our caching layer reduces latency for returning users.","audienceLevel":1,"domain":"tech"}'

check_once() {  # check_once <expected-sha> → 0 if every check passes; prints the first failure
    local sha=$1 body

    for unit in "$SERVICES_ML" "$SERVICES_SERVER"; do
        systemctl is-active --quiet "$unit" || { echo "$unit is not active"; return 1; }
    done
    if worker_required; then
        systemctl is-active --quiet "$SERVICES_WORKER" || { echo "$SERVICES_WORKER is not active"; return 1; }
        curl -fs -m 3 "http://127.0.0.1:$WORKER_METRICS_PORT/metrics" >/dev/null \
            || { echo "worker metrics endpoint not answering"; return 1; }
    fi

    # ML service: up, running the new code, and (if enabled) model loaded.
    body=$(curl -fs -m 5 "http://127.0.0.1:$ML_PORT/health") || { echo "ML /health not answering"; return 1; }
    python3 - "$sha" "$body" <<'PY' || return 1
import json, sys
sha, h = sys.argv[1], json.loads(sys.argv[2])
if h.get("status") != "ok": sys.exit(print("ML status != ok") or 1)
if h.get("release") not in (sha, None): sys.exit(print(f"ML is running {h.get('release')}, expected {sha}") or 1)
if h.get("model_enabled") and not h.get("model_loaded"): sys.exit(print("ML model enabled but not loaded") or 1)
PY

    # Server readiness: live dependency checks (ML, Redis when the queue is on).
    body=$(curl -s -m 10 -w '\n%{http_code}' "http://127.0.0.1:$SERVER_PORT/health/ready") \
        || { echo "server /health/ready not answering"; return 1; }
    [[ ${body##*$'\n'} == 200 ]] || { echo "server not ready: ${body%$'\n'*}"; return 1; }
    [[ $body == *"\"release\":\"$sha\""* ]] || { echo "server is not running $sha"; return 1; }

    # Smoke test: a real scoring request end to end through Node → Python.
    body=$(curl -fs -m 20 -H 'Content-Type: application/json' -d "$SMOKE_BODY" \
        "http://127.0.0.1:$SERVER_PORT/api/analyze-technicality") \
        || { echo "smoke request /api/analyze-technicality failed"; return 1; }
    [[ $body == *'"technicalLoadScore":'* ]] || { echo "smoke response missing technicalLoadScore"; return 1; }

    [[ -f $CURRENT_LINK/client/dist/index.html ]] || { echo "client/dist/index.html missing"; return 1; }
    return 0
}

restart_counts() {
    local units=("$SERVICES_ML" "$SERVICES_SERVER")
    worker_required && units+=("$SERVICES_WORKER")
    for u in "${units[@]}"; do printf '%s=%s ' "$u" "$(systemctl show -p NRestarts --value "$u")"; done
}

verify() {  # verify <expected-sha>
    local sha=$1 deadline=$((SECONDS + HEALTH_TIMEOUT)) reason="" down_streak=0
    log "health check for $sha (timeout ${HEALTH_TIMEOUT}s)"
    while (( SECONDS < deadline )); do
        if reason=$(check_once "$sha"); then
            # Passing once is not enough: a unit with Restart=always can look
            # healthy between crashes. Hold for SOAK_SECONDS and require that
            # nothing restarted in the meantime.
            local before after
            before=$(restart_counts)
            log "  passed; soaking ${SOAK_SECONDS}s"
            sleep "$SOAK_SECONDS"
            after=$(restart_counts)
            if [[ $before != "$after" ]]; then
                reason="service restarted during soak ($before→ $after)"
            elif reason=$(check_once "$sha"); then
                log "  healthy ✓"
                return 0
            fi
        fi
        log "  not healthy yet: $reason"
        # A unit that is down (crashed on boot) will not come back by waiting;
        # waiting the full timeout would just be minutes of downtime before
        # the rollback. Slow-but-alive (model still loading) keeps waiting.
        if [[ $reason == *"is not active"* ]]; then
            if (( ++down_streak >= 3 )); then
                log "  unit stayed down for 3 checks; not waiting out the timeout"
                break
            fi
        else
            down_streak=0
        fi
        sleep 5
    done
    log "health check FAILED for $sha: $reason"
    log "recent logs:"
    journalctl -u "$SERVICES_SERVER" -u "$SERVICES_ML" -n 30 --no-pager 2>/dev/null | sed 's/^/      /' || true
    return 1
}

# ── Housekeeping ──────────────────────────────────────────────────────────
prune() {
    local cur prev keep=()
    cur=$(current_release); prev=$(previous_release)
    # Release dir names are always hex SHAs, so ls | grep is safe here.
    # shellcheck disable=SC2010
    mapfile -t keep < <(ls -1t "$RELEASES_DIR" | grep -E '^[0-9a-f]{7,40}$' | head -n "$KEEP_RELEASES")
    for dir in "$RELEASES_DIR"/*/; do
        local sha; sha=$(basename "$dir")
        [[ $sha =~ ^[0-9a-f]{7,40}$ ]] || continue
        [[ $sha == "$cur" || $sha == "$prev" ]] && continue
        printf '%s\n' "${keep[@]}" | grep -qx "$sha" && continue
        log "pruning old release $sha"
        rm -rf "$dir"
    done
    # Drop venvs no kept release links to.
    local used; used=$(find "$RELEASES_DIR" -maxdepth 3 -path '*/ml/venv' -type l -exec readlink -f {} \; | sort -u)
    for v in "$SHARED_DIR"/venvs/*/; do
        [[ -d $v ]] || continue
        grep -qx "$(readlink -f "$v")" <<<"$used" || { log "pruning unused venv $(basename "$v")"; rm -rf "$v"; }
    done
    rm -rf "$RELEASES_DIR"/.tmp-*
    find "$LOG_DIR" -name '*.log' -mtime +30 -delete 2>/dev/null || true
}

# ── Commands ──────────────────────────────────────────────────────────────
cmd_deploy() {
    local sha=${1:?usage: deploy.sh deploy <sha>}
    git -C "$REPO_DIR" fetch --quiet origin "$DEPLOY_BRANCH"
    sha=$(git -C "$REPO_DIR" rev-parse --verify "$sha^{commit}") || fail "unknown commit $1"

    local prev; prev=$(current_release)
    log "deploying $sha (live: ${prev:-none})"

    build_release "$sha"

    if [[ $sha == "$prev" ]]; then
        log "$sha is already live; restarting and re-verifying"
        restart_services
    else
        switch_to "$sha"
    fi

    if verify "$sha"; then
        [[ $sha != "$prev" ]] && history_push "$sha"
        prune
        log "DEPLOY OK: $sha is live"
        return 0
    fi

    # ── Automatic rollback ──
    if [[ -z $prev || $prev == "$sha" ]]; then
        log "DEPLOY FAILED and there is no previous release to roll back to"
        exit 4
    fi
    log "ROLLING BACK to $prev"
    switch_to "$prev"
    if verify "$prev"; then
        log "ROLLED BACK: $sha failed its health check; $prev is live again"
        exit 3
    fi
    log "ROLLBACK FAILED: $prev is also unhealthy — needs manual attention"
    exit 4
}

cmd_rollback() {
    local target=${1:-} cur
    cur=$(current_release)
    [[ -n $target ]] || target=$(previous_release)
    [[ -n $target ]] || fail "no previous release recorded to roll back to"
    target=$(basename "$(ls -d "$RELEASES_DIR/$target"* 2>/dev/null | head -n1)") || true
    [[ -f $RELEASES_DIR/$target/.build-complete ]] || fail "release $target not found"
    log "rolling back $cur -> $target"
    switch_to "$target"
    if verify "$target"; then
        # Pop the release we rolled back *from* so a second rollback goes
        # further back instead of bouncing between the same two.
        if [[ -f $HISTORY_FILE ]]; then
            grep -vx "$cur" "$HISTORY_FILE" > "$HISTORY_FILE.tmp" || true
            mv "$HISTORY_FILE.tmp" "$HISTORY_FILE"
        fi
        grep -qx "$target" "$HISTORY_FILE" 2>/dev/null || history_push "$target"
        log "ROLLBACK OK: $target is live"
        return 0
    fi
    log "ROLLBACK FAILED: $target is unhealthy too"
    exit 4
}

cmd_status() {
    echo "live:      $(current_release)"
    echo "previous:  $(previous_release)"
    echo "queue:     $(queue_enabled && echo on || echo off)"
    echo "releases:"
    # shellcheck disable=SC2010
    ls -1t "$RELEASES_DIR" 2>/dev/null | grep -E '^[0-9a-f]{7,40}$' | sed 's/^/  /'
}

main() {
    local cmd=${1:-}; shift || true
    [[ $EUID -eq 0 || -n ${DEPLOY_ALLOW_NONROOT:-} ]] || fail "run as root (it restarts systemd units)"
    if [[ $cmd =~ ^(deploy|rollback|build)$ ]]; then
        exec 9>"${DEPLOY_LOCK:-/var/lock/voxplain-deploy.lock}"
        flock -n 9 || fail "another deploy is running"
    fi
    case $cmd in
        deploy)   cmd_deploy "$@" ;;
        rollback) cmd_rollback "$@" ;;
        verify)   verify "$(current_release)" ;;
        build)    build_release "$(git -C "$REPO_DIR" rev-parse --verify "${1:?sha}^{commit}")" ;;
        status)   cmd_status ;;
        *) sed -n '2,15p' "$0"; exit 2 ;;
    esac
}

main "$@"
