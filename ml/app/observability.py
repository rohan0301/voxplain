"""
Structured logs + Prometheus metrics for the ML service.

Logs: one JSON object per line on stdout (journald keeps them), e.g.

    {"ts": "...", "level": "info", "service": "voxplain-ml", "msg": "request",
     "method": "POST", "route": "/analyze/sentences", "status": 200, "duration_ms": 41.7}

Metrics: served on a separate loopback-only port (ML_METRICS_PORT, default
9466) so nothing proxied by nginx can reach them. Latency is recorded as
histograms so Prometheus can compute p50/p95/p99 after the fact.
"""

from __future__ import annotations

import json
import logging
import os
import sys
import time
from contextlib import contextmanager
from datetime import datetime, timezone
from pathlib import Path

from prometheus_client import Histogram, start_http_server
from starlette.middleware.base import BaseHTTPMiddleware
from starlette.requests import Request

SERVICE = os.getenv("SERVICE_NAME", "voxplain-ml")


def _read_revision() -> str | None:
    # deploy/deploy.sh writes the release's git SHA to ml/REVISION.
    try:
        return (Path(__file__).resolve().parent.parent / "REVISION").read_text().strip() or None
    except OSError:
        return None


RELEASE = os.getenv("RELEASE_SHA") or _read_revision() or "dev"

LATENCY_BUCKETS = (0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10, 30)

REQUEST_DURATION = Histogram(
    "voxplain_ml_http_request_duration_seconds",
    "ML service request latency by route template, method and status",
    ["method", "route", "status"],
    buckets=LATENCY_BUCKETS,
)

INFERENCE_DURATION = Histogram(
    "voxplain_ml_inference_duration_seconds",
    "Time spent inside model / metrics computation, excluding HTTP overhead",
    ["kind"],
    buckets=LATENCY_BUCKETS,
)

INFERENCE_BATCH_SIZE = Histogram(
    "voxplain_ml_inference_batch_size",
    "Sentences per batched DistilBERT forward pass",
    buckets=(1, 2, 5, 10, 20, 50, 100, 200),
)


class JsonFormatter(logging.Formatter):
    def format(self, record: logging.LogRecord) -> str:
        payload = {
            "ts": datetime.now(timezone.utc).isoformat(timespec="milliseconds"),
            "level": record.levelname.lower(),
            "service": SERVICE,
            "release": RELEASE,
            "msg": record.getMessage(),
        }
        payload.update(getattr(record, "fields", {}))
        if record.exc_info:
            payload["exc"] = self.formatException(record.exc_info)
        return json.dumps(payload, default=str)


def get_logger() -> logging.Logger:
    logger = logging.getLogger(SERVICE)
    if not logger.handlers:
        handler = logging.StreamHandler(sys.stdout)
        handler.setFormatter(JsonFormatter())
        logger.addHandler(handler)
        logger.setLevel(os.getenv("LOG_LEVEL", "INFO").upper())
        logger.propagate = False
    return logger


log = get_logger()


def log_event(msg: str, level: int = logging.INFO, **fields) -> None:
    log.log(level, msg, extra={"fields": fields})


@contextmanager
def timed_inference(kind: str):
    start = time.perf_counter()
    try:
        yield
    finally:
        INFERENCE_DURATION.labels(kind=kind).observe(time.perf_counter() - start)


class RequestMetricsMiddleware(BaseHTTPMiddleware):
    """Time every request and emit one structured log line for it."""

    async def dispatch(self, request: Request, call_next):
        start = time.perf_counter()
        status = 500
        try:
            response = await call_next(request)
            status = response.status_code
            return response
        finally:
            elapsed = time.perf_counter() - start
            # Route template, not the raw path, to keep label cardinality bounded.
            route = getattr(request.scope.get("route"), "path", "unmatched")
            REQUEST_DURATION.labels(request.method, route, str(status)).observe(elapsed)
            if route != "/health":
                log_event(
                    "request",
                    level=logging.ERROR if status >= 500 else logging.INFO,
                    method=request.method,
                    route=route,
                    status=status,
                    duration_ms=round(elapsed * 1000, 1),
                    request_id=request.headers.get("x-request-id"),
                )


def start_metrics_server() -> None:
    port = int(os.getenv("ML_METRICS_PORT", "9466"))
    try:
        start_http_server(port, addr="127.0.0.1")
        log_event("metrics server started", port=port)
    except OSError as exc:
        # e.g. uvicorn --workers N: only the first worker can bind the port.
        log_event("metrics server not started", level=logging.WARNING, port=port, error=str(exc))
