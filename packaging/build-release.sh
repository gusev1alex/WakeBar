#!/bin/bash
set -euo pipefail
PROJECT="$(cd "$(dirname "$0")/.." && pwd -P)"
PACK="$PROJECT/packaging"
# Compile backend first. Path arguments are explicit; no installation or power changes.
BACK_BIN="$PROJECT/backend/wakebarctl"
if [[ ! -x "$BACK_BIN" ]]; then (cd "$PROJECT/backend" && go build -trimpath -o "$BACK_BIN" .); fi
RELEASE="${1:-$PROJECT/release}"
APP="$RELEASE/WakeBar.app"
if [[ -e "$APP" ]]; then printf 'Release bundle already exists: %s\nUse a new release folder for another build.\n' "$APP" >&2; exit 1; fi
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
/bin/bash "$PROJECT/frontend/build.sh" "$APP/Contents/MacOS/WakeBar"
cp "$BACK_BIN" "$APP/Contents/MacOS/wakebarctl"
cp "$PACK/Info.plist" "$APP/Contents/Info.plist"
cp "$PACK/WakeBar.icns" "$APP/Contents/Resources/WakeBar.icns"
cp "$PACK/Install Helper.command" "$PACK/Uninstall Helper.command" "$APP/Contents/Resources/"
cp "$PROJECT/backend/install-helper.sh" "$PROJECT/backend/uninstall-helper.sh" "$APP/Contents/Resources/"
cp "$PROJECT/README.md" "$APP/Contents/Resources/README.md"
chmod +x "$APP/Contents/MacOS/"* "$APP/Contents/Resources/"*.command
/usr/bin/plutil -lint "$APP/Contents/Info.plist"
/usr/bin/codesign --force --sign - --timestamp=none "$APP/Contents/MacOS/wakebarctl"
/usr/bin/codesign --force --sign - --timestamp=none "$APP"
/usr/bin/codesign --verify --deep --strict --verbose=2 "$APP"
file "$APP/Contents/MacOS/"*
/usr/bin/ditto -c -k --sequesterRsrc --keepParent "$APP" "$RELEASE/WakeBar-macOS-arm64.zip"
printf '\nBuilt: %s\n' "$APP"
