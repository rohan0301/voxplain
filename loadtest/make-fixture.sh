#!/usr/bin/env bash
# Regenerate loadtest/fixtures/sample-60s.webm: 60s of mono Opus with a slowly
# varying volume (so volume-decay analysis has something to measure). Any real
# recording works too — pass AUDIO=path/to/file.webm to k6 instead.
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p fixtures
ffmpeg -loglevel error -y -f lavfi \
  -i "sine=frequency=220:duration=60,volume='0.4+0.3*sin(2*PI*t/4)':eval=frame" \
  -ac 1 -ar 16000 -c:a libopus -b:a 24k fixtures/sample-60s.webm
echo "wrote $(pwd)/fixtures/sample-60s.webm"
