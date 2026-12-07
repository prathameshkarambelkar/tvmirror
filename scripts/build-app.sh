#!/bin/bash
# Build TVMirror.app (release) into dist/.
# Ad-hoc signed, but with a fixed designated requirement (the bundle id), so
# macOS keeps the Screen Recording permission across rebuilds.
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release --product TVMirror
swift build -c release --product tvmirror-cli
BIN="$(swift build -c release --show-bin-path)"

APP="dist/TVMirror.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/TVMirror" "$APP/Contents/MacOS/TVMirror"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp "$BIN/tvmirror-cli" dist/tvmirror-cli

codesign --force --sign - --identifier io.github.tvmirror \
    -r='designated => identifier "io.github.tvmirror"' "$APP"
echo "Built $APP and dist/tvmirror-cli"
