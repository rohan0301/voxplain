# Voxplain operations

How Voxplain is deployed, rolled back, monitored and load-tested on its single
EC2 box (t3.small, Ubuntu 24.04, nginx + systemd).

## 1. Deploys and automated rollback

```
/home/ubuntu/voxplain            → symlink to the live release (units + nginx point here)
/home/ubuntu/voxplain-releases/  → one fully built directory per commit (last 3 kept)
/home/ubuntu/voxplain-shared/    → .env files, model weights, uploads, Python venvs
/home/ubuntu/voxplain-repo/      → git clone, used only to fetch + export source
```

A push to `main` runs `.github/workflows/deploy.yml`:

1. **Build** the commit into its own release directory over SSM (`deploy/deploy.sh deploy <sha>`).
   Nothing that is serving traffic is touched. A failed build exits 1 and the live release is unchanged.
2. **Switch** with an atomic symlink swap, then restart `voxplain-ml`, `voxplain-server` and `voxplain-worker`.
3. **Health check** on the box:
   - every unit is active
   - ML `/health` reports the new SHA, with the model loaded when it is enabled
   - server `/health/ready` passes its live checks of ML and Redis
   - a real `/api/analyze-technicality` request succeeds
   - nothing restarts during a 20 s soak

   A unit that stays down fails fast after about 15 s instead of waiting out the timeout.
4. **Automatic rollback** if the check fails: swap back to the previous release, restart, and re-verify (exit 3).
   No rebuild is needed because the old release is still on disk.
5. **Public smoke test** from GitHub Actions: `https://voxplain.com/api/health` must report the new SHA and the
   site must serve the app. If not, the workflow runs the rollback itself.

Manual rollback: **Actions → Deploy to EC2 → Run workflow → action = rollback** (optionally pass a SHA).
On the box: `sudo bash /home/ubuntu/voxplain/deploy/deploy.sh status | rollback | verify`.

### One-time migration

The new workflow expects the release layout, so set it up on the box before merging to `main`:

```bash
# 1. push this work to a branch (not main), then on the box:
cd /home/ubuntu/voxplain
sudo git fetch origin ops/rollback-monitoring-queue
sudo bash -c 'git show FETCH_HEAD:deploy/bootstrap.sh > /tmp/voxplain-bootstrap.sh'
# 2. migrate: builds from the fetched commit without touching the live checkout
sudo bash /tmp/voxplain-bootstrap.sh FETCH_HEAD
# 3. merge the branch to main; that push is the first deploy through the new pipeline
```

`bootstrap.sh`:

- installs Redis (localhost only, `noeviction`)
- copies `server/.env`, `ml/.env`, `client/.env*` (`VITE_API_URL` must be in one of these, since the client is built
  on the box) and the model weights into `voxplain-shared/`
- installs the `voxplain-worker` unit
- builds the first release and turns `/home/ubuntu/voxplain` into the symlink

If that release fails its health check, the script restores the original directory. Your existing
`voxplain-server` / `voxplain-ml` units and nginx config are not modified; they keep pointing at
`/home/ubuntu/voxplain/...`.

## 2. Monitoring

**Logs:** every request is logged as one JSON line, both in Node (pino) and in Python. Each line carries the route,
status, latency, request ID (also returned to the client as `X-Request-Id`) and the release SHA.

```bash
journalctl -u voxplain-server -o cat | jq 'select(.msg=="request completed") | {route: .req.url, ms: .responseTime}'
```

**Metrics:** Prometheus histograms are served on loopback-only ports: server `:9464`, worker `:9465`, ML `:9466`.

| Metric | What it answers |
|---|---|
| `voxplain_scoring_duration_seconds` | p95 time to score a transcript |
| `voxplain_http_request_duration_seconds{route}` | latency per API route |
| `voxplain_ml_call_duration_seconds{endpoint}` | how long Node waits on Python |
| `voxplain_ml_inference_duration_seconds{kind}` | time inside DistilBERT / metrics |
| `voxplain_transcription_stage_duration_seconds{stage}` | AssemblyAI vs ffmpeg time |
| `voxplain_upload_job_duration_seconds{phase}` | queue wait vs processing time |
| `voxplain_upload_queue_jobs{state}` | queue depth |

**Prometheus + Grafana** (on the box, everything bound to 127.0.0.1, about 450 MB RAM cap):

```bash
sudo apt-get install -y docker.io docker-compose-v2
cd /home/ubuntu/voxplain/monitoring && GRAFANA_ADMIN_PASSWORD=... sudo -E docker compose up -d
# from your laptop: tunnel Grafana through SSM; no security-group change needed
aws ssm start-session --target i-082f408731d904600 --region us-east-2 \
  --document-name AWS-StartPortForwardingSession \
  --parameters '{"portNumber":["3001"],"localPortNumber":["3001"]}'
# open http://localhost:3001 → Voxplain / "Voxplain — overview"
```

The p95 query behind the "p95 scoring latency" panel:

```
histogram_quantile(0.95, sum by (le) (rate(voxplain_scoring_duration_seconds_bucket[5m])))
```

## 3. Upload queue

When `UPLOAD_QUEUE=on` (and `REDIS_URL` is set), `POST /api/transcribe` saves the file, enqueues a BullMQ job and
returns `202 {jobId}` in milliseconds. The client polls `GET /api/jobs/:id`, and the `voxplain-worker` process does
the transcription and ffmpeg work.

- **Bounded concurrency:** `UPLOAD_WORKER_CONCURRENCY` caps how many jobs run at once.
- **No timeouts on long recordings:** the upload request no longer outlives nginx's proxy timeout.
- **Jobs survive deploys:** a job cut off by a restart is retried.
- **Graceful degradation:** if Redis is down, the API processes uploads inline (as before), and `/health/ready`
  reports not-ready.

**Tuning:** transcription is mostly waiting on AssemblyAI (I/O), and only the ffmpeg pass uses CPU. Size
`UPLOAD_WORKER_CONCURRENCY` by memory (the worker unit has `MemoryMax=600M`) and by how much end-to-end latency
you accept under bursts. Watch `voxplain_upload_job_duration_seconds{phase="wait"}`: if wait time climbs,
concurrency is too low.

## 4. Load testing (k6)

Load tests must not spend AssemblyAI credit or trip the rate limits. On the server, temporarily set in
`voxplain-shared/server.env`:

```
LOADTEST_TOKEN=<32 random chars>        # lets k6 past the rate limiters
LOADTEST_MOCK_TRANSCRIPTION=true        # token-bearing uploads skip AssemblyAI…
LOADTEST_MOCK_TRANSCRIBE_MS=8000        # …and wait this long instead (≈ real AssemblyAI time)
```

Restart `voxplain-server` and `voxplain-worker`. Uploads still run the real ffmpeg analysis. Unset all three
afterwards.

```bash
export BASE_URL=https://voxplain.com/api LOADTEST_TOKEN=...
# scoring alone; raise RATE until p95 bends to find the box's limit
k6 run -e BASE_URL -e LOADTEST_TOKEN -e RATE=5 --summary-export loadtest/results/scoring.json loadtest/k6/scoring.js

# before: UPLOAD_QUEUE=off
k6 run -e BASE_URL -e LOADTEST_TOKEN --summary-export loadtest/results/before.json loadtest/k6/mixed.js
# after: UPLOAD_QUEUE=on, then restart server + worker
k6 run -e BASE_URL -e LOADTEST_TOKEN --summary-export loadtest/results/after.json loadtest/k6/mixed.js

python3 loadtest/compare.py loadtest/results/before.json loadtest/results/after.json
```

Run k6 from your laptop, not the box, so the load generator doesn't compete for the CPU it is measuring.

**Before quoting a scoring number:** with `MODEL_SCORING` off (the default), scoring is the Node heuristic plus the
Python metrics, and DistilBERT is not on the request path. Turn `MODEL_SCORING=on` (with `LOAD_BERT_MODEL=true`)
before measuring if you want to describe the number as model inference latency.
