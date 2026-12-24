#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
SDK=$(xcrun --show-sdk-path)
OUTPUT="${1:-WakeBarUI}"
xcrun swiftc -swift-version 5 -parse-as-library -O -sdk "$SDK" -target arm64-apple-macos26.0 WakeBar.swift WakeTime.swift BatteryInfo.swift WakeContrast.swift -o "$OUTPUT"
