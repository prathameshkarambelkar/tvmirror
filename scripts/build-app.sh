#!/bin/bash
# Build TVMirror.app (release, universal: Apple Silicon + Intel) into dist/.
# Ad-hoc signed, but with a fixed designated requirement (the bundle id), so
# macOS keeps the Screen Recording permission across rebuilds.
#
#   ./scripts/build-app.sh            build dist/TVMirror.app and dist/tvmirror-cli
#   ./scripts/build-app.sh --release  also make the release DMG and zips in dist/
#
# That fixed requirement only checks the bundle id, so any program on the Mac that signs
# itself with the same id could use the permission too. To avoid that, sign with a real
# certificate (its requirement names your team, and also survives rebuilds):
#
#   SIGN_IDENTITY="Developer ID Application: Name (TEAMID)" ./scripts/build-app.sh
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

if [[ -n "${SIGN_IDENTITY:-}" ]]; then
    # Hardened runtime and a timestamp: both needed for notarization.
    codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" --identifier io.github.tvmirror "$APP"
    codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" dist/tvmirror-cli
else
    codesign --force --sign - --identifier io.github.tvmirror \
        -r='designated => identifier "io.github.tvmirror"' "$APP"
    codesign --force --sign - dist/tvmirror-cli
fi
echo "Built $APP and dist/tvmirror-cli ($(lipo -archs "$APP/Contents/MacOS/TVMirror"))"

if [[ "${1:-}" == "--release" || "${1:-}" == "--zip" ]]; then
    VERSION=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" Resources/Info.plist)
    rm -f dist/*.zip dist/*.dmg
    ditto -c -k --keepParent "$APP" "dist/TVMirror-$VERSION.zip"
    ditto -c -k dist/tvmirror-cli "dist/tvmirror-cli-$VERSION.zip"

    # DMG: the app next to an Applications shortcut, so installing is one drag.
    STAGE="$(mktemp -d)/TVMirror"
    mkdir -p "$STAGE"
    ditto "$APP" "$STAGE/TVMirror.app"
    ln -s /Applications "$STAGE/Applications"
    cp Resources/AppIcon.icns "$STAGE/.VolumeIcon.icns"
    hdiutil create -quiet -volname "TVMirror $VERSION" -srcfolder "$STAGE" -fs HFS+ \
        -format UDRW -ov "dist/rw.dmg"
    # Give the mounted disk the app's icon.
    DEV=$(hdiutil attach -nobrowse -noverify -noautoopen "dist/rw.dmg" | awk '/Apple_HFS/ {print $1}')
    MNT="/Volumes/TVMirror $VERSION"
    if command -v SetFile >/dev/null; then SetFile -a C "$MNT"; fi
    hdiutil detach -quiet "$DEV"
    hdiutil convert -quiet "dist/rw.dmg" -format UDZO -imagekey zlib-level=9 -o "dist/TVMirror-$VERSION.dmg"
    rm -f dist/rw.dmg
    rm -rf "$(dirname "$STAGE")"
    echo "Made dist/TVMirror-$VERSION.dmg, dist/TVMirror-$VERSION.zip and dist/tvmirror-cli-$VERSION.zip"
fi
