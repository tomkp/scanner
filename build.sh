#!/bin/zsh
# Builds Scanner.app.
#
#   ./build.sh            Build for this Mac and install into ~/Applications.
#   ./build.sh release    Build a universal, notarised app and zip it for distribution
#                         (build/Scanner-<version>.zip). Nothing is installed.
#
# Signing uses your "Developer ID Application" certificate if you have one, otherwise
# an ad-hoc signature (fine for your own Mac; other Macs will refuse to open it).
#
#   SIGN_IDENTITY    Certificate to sign with, or "-" for ad hoc. Default: auto-detect.
#   NOTARY_PROFILE   notarytool keychain profile, for release. Default: scanner-notary.
#                    Create it once with:
#                      xcrun notarytool store-credentials scanner-notary \
#                        --apple-id <you@example.com> --team-id <TEAMID>
#   VERSION          Version number to stamp. Default: the one in Resources/Info.plist.
set -euo pipefail
cd "$(dirname "$0")"

MODE=${1:-install}
if [[ $MODE != install && $MODE != release ]]; then
  echo "usage: $0 [release]" >&2
  exit 2
fi

APP=build/Scanner.app
PLIST=$APP/Contents/Info.plist

if [[ -z ${SIGN_IDENTITY:-} ]]; then
  SIGN_IDENTITY=$(security find-identity -v -p codesigning 2>/dev/null \
    | sed -n 's/.*"\(Developer ID Application: [^"]*\)".*/\1/p' | head -1)
  SIGN_IDENTITY=${SIGN_IDENTITY:--}
fi
if [[ $MODE == release && $SIGN_IDENTITY == - ]]; then
  echo "A release needs a Developer ID Application certificate (none found)." >&2
  exit 1
fi

# A release runs on both Apple silicon and Intel Macs.
BUILD_ARGS=(-c release)
[[ $MODE == release ]] && BUILD_ARGS+=(--arch arm64 --arch x86_64)
swift build $BUILD_ARGS

# App icon (only regenerated if missing).
if [[ ! -f build/AppIcon.icns ]]; then
  mkdir -p build/AppIcon.iconset
  swift scripts/make-icon.swift build/icon-1024.png
  for s in 16 32 128 256 512; do
    sips -z $s $s build/icon-1024.png --out build/AppIcon.iconset/icon_${s}x${s}.png >/dev/null
    sips -z $((s*2)) $((s*2)) build/icon-1024.png --out build/AppIcon.iconset/icon_${s}x${s}@2x.png >/dev/null
  done
  iconutil -c icns build/AppIcon.iconset -o build/AppIcon.icns
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$(swift build $BUILD_ARGS --show-bin-path)/Scanner" "$APP/Contents/MacOS/Scanner"
cp Resources/Info.plist "$PLIST"

# SwiftPM records the minimum macOS version as the SDK the app was built with, and
# macOS then treats the app as if it were built years ago: it gets the old look, with
# controls laid out wrongly. Record the SDK really used.
MIN_OS=$(/usr/libexec/PlistBuddy -c "Print :LSMinimumSystemVersion" "$PLIST")
xcrun vtool -set-build-version macos "$MIN_OS" "$(xcrun --sdk macosx --show-sdk-version)" -replace \
  -output "$APP/Contents/MacOS/Scanner" "$APP/Contents/MacOS/Scanner" 2>/dev/null
cp build/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

# Version: as given, else from Info.plist. Build number: the number of commits.
if [[ -n ${VERSION:-} ]]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$PLIST"
fi
VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$PLIST")
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $(git rev-list --count HEAD 2>/dev/null || echo 1)" "$PLIST"

if [[ $SIGN_IDENTITY == - ]]; then
  codesign --force --sign - "$APP"
elif [[ $MODE == release ]]; then
  # Notarisation requires the hardened runtime and a secure timestamp.
  codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$APP"
else
  codesign --force --options runtime --sign "$SIGN_IDENTITY" "$APP"
fi
codesign --verify --strict "$APP"

if [[ $MODE == install ]]; then
  rm -rf ~/Applications/Scanner.app
  mkdir -p ~/Applications
  cp -R "$APP" ~/Applications/Scanner.app
  echo "Installed ~/Applications/Scanner.app ($VERSION, signed: $SIGN_IDENTITY)"
  exit 0
fi

ZIP=build/Scanner-$VERSION.zip
rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"
xcrun notarytool submit "$ZIP" --keychain-profile "${NOTARY_PROFILE:-scanner-notary}" --wait
xcrun stapler staple "$APP"
# Zip again, so the download carries the stapled ticket and opens offline.
rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"
spctl --assess --type execute --verbose "$APP"
echo "Built $ZIP"
echo "Publish it with: gh release create v$VERSION $ZIP --generate-notes"
echo "Then update the cask: packaging/homebrew-cask.sh $VERSION $ZIP > ../homebrew-tap/Casks/scanner.rb"
