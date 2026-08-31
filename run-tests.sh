#!/bin/bash
# Build + full offline regression: unit suite, then the PTP-IP mock server
# round-trip. The mock lives in Tools/ so a tmp clean can't kill it again.
set -e
cd "$(dirname "$0")"
swift build -c release
.build/release/fuji-unit-test
python3 Tools/fuji_mock.py & MOCK=$!
trap "kill $MOCK 2>/dev/null" EXIT
sleep 1
.build/release/fuji-mock-test
kill $MOCK 2>/dev/null || true
