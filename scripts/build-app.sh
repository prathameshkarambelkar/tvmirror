#!/bin/bash
# Build TVMirror.app (release) into dist/. Ad-hoc signed: fine for your own Mac.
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
cp "$BIN/tvmirror-cli" dist/tvmirror-cli

codesign --force --deep --sign - "$APP"
echo "Built $APP and dist/tvmirror-cli"
