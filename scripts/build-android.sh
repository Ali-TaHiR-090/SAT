#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/env.sh

cd android
./gradlew testDebugUnitTest assembleDebug --no-daemon "$@"
ls -lh app/build/outputs/apk/debug/app-debug.apk
