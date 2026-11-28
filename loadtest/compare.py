#!/usr/bin/env python3
"""
Print a before/after table from two k6 --summary-export files.

    python3 loadtest/compare.py loadtest/results/before.json loadtest/results/after.json

Copy the numbers straight into a resume bullet; they are your box's, not a guess.
"""

import json
import sys

ROWS = [
    ("scoring_ms", "p(50)", "Scoring p50", "ms"),
    ("scoring_ms", "p(95)", "Scoring p95", "ms"),
    ("scoring_ms", "p(99)", "Scoring p99", "ms"),
    ("upload_accept_ms", "p(50)", "Upload accept p50", "ms"),
    ("upload_accept_ms", "p(95)", "Upload accept p95", "ms"),
    ("upload_e2e_ms", "p(50)", "Upload end-to-end p50", "ms"),
    ("upload_e2e_ms", "p(95)", "Upload end-to-end p95", "ms"),
    ("scoring_errors", "rate", "Scoring error rate", "%"),
    ("upload_errors", "rate", "Upload error rate", "%"),
]


def load(path):
    with open(path) as f:
        return json.load(f)["metrics"]


def get(metrics, name, stat):
    m = metrics.get(name)
    if not m:
        return None
    if stat == "p(50)":
        stat = "med"
    if stat == "rate" and "value" in m and name.endswith("errors"):
        return m["value"]
    return m.get(stat, m.get("value"))


def fmt(v, unit):
    if v is None:
        return "—"
    if unit == "%":
        return f"{v * 100:.1f}%"
    if unit == "ms":
        return f"{v / 1000:.2f}s" if v >= 1000 else f"{v:.0f}ms"
    return f"{v:.1f} {unit}"


def main():
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    before, after = load(sys.argv[1]), load(sys.argv[2])
    print(f"{'metric':<26}{'before':>10}{'after':>10}   change")
    print("-" * 62)
    for name, stat, label, unit in ROWS:
        b, a = get(before, name, stat), get(after, name, stat)
        change = ""
        # Differences under 10% are run-to-run noise; do not dress them up.
        if b and a and unit == "ms" and abs(a - b) / b >= 0.10:
            change = f"{b / a:,.1f}× faster" if a < b else f"{a / b:,.1f}× slower"
        elif b and a and unit == "ms":
            change = "~same"
        print(f"{label:<26}{fmt(b, unit):>10}{fmt(a, unit):>10}   {change}")


if __name__ == "__main__":
    main()
