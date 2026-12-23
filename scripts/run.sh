#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
./scripts/build-app.sh
pkill -x Murmur 2>/dev/null || true
sleep 0.3
open build/Murmur.app
