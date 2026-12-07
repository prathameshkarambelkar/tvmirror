#!/bin/bash
# Build TVMirror.app (release, universal: Apple Silicon + Intel) into dist/.
# Ad-hoc signed, but with a fixed designated requirement (the bundle id), so
# macOS keeps the Screen Recording permission across rebuilds.
#
#   ./scripts/build-app.sh            build dist/TVMirror.app and dist/tvmirror-cli
#   ./scripts/build-app.sh --zip      also make release zips in dist/
set -euo pipefail
cd "$(dirname "$0")/.."

ARCHS=(--arch arm64 --arch x86_64)
swift build -c release "${ARCHS[@]}" --product TVMirror
swift build -c release "${ARCHS[@]}" --product tvmirror-cli
BIN="$(swift build -c release "${ARCHS[@]}" --show-bin-path)"

APP="dist/TVMirror.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/TVMirror" "$APP/Contents/MacOS/TVMirror"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp "$BIN/tvmirror-cli" dist/tvmirror-cli

codesign --force --sign - --identifier io.github.tvmirror \
    -r='designated => identifier "io.github.tvmirror"' "$APP"
codesign --force --sign - dist/tvmirror-cli
echo "Built $APP and dist/tvmirror-cli ($(lipo -archs "$APP/Contents/MacOS/TVMirror"))"

if [[ "${1:-}" == "--zip" ]]; then
    VERSION=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" Resources/Info.plist)
    rm -f dist/*.zip
    ditto -c -k --keepParent "$APP" "dist/TVMirror-$VERSION.zip"
    ditto -c -k dist/tvmirror-cli "dist/tvmirror-cli-$VERSION.zip"
    echo "Zipped dist/TVMirror-$VERSION.zip and dist/tvmirror-cli-$VERSION.zip"
fi
