#!/bin/bash
# Build + offline regression.
set -e
cd "$(dirname "$0")"
swift build -c release
.build/release/fuji-unit-test
