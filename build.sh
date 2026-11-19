#!/bin/zsh
# Builds Scanner.app and installs it into ~/Applications.
set -euo pipefail
cd "$(dirname "$0")"

APP=build/Scanner.app

swift build -c release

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
cp "$(swift build -c release --show-bin-path)/Scanner" "$APP/Contents/MacOS/Scanner"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp build/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
codesign --force --sign - "$APP"

rm -rf ~/Applications/Scanner.app
cp -R "$APP" ~/Applications/Scanner.app
echo "Installed ~/Applications/Scanner.app"
