#!/bin/bash
# Builds build/Pidstop.app (release). With --install the app is copied to ~/Applications,
# the `pid` command is linked and the app is launched.
set -euo pipefail
cd "$(dirname "$0")/.."

APP="build/Pidstop.app"

echo "→ swift build (release)"
swift build -c release

if [ ! -f Resources/AppIcon.icns ]; then
  echo "→ rendering app icon"
  rm -rf build/AppIcon.iconset
  swift scripts/make-icon.swift build/AppIcon.iconset
  iconutil -c icns build/AppIcon.iconset -o Resources/AppIcon.icns
fi

echo "→ assembling bundle"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$(swift build -c release --show-bin-path)/Pidstop" "$APP/Contents/MacOS/Pidstop"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
codesign --force --sign - --timestamp=none "$APP" >/dev/null
echo "✓ $APP"

if [ "${1:-}" = "--install" ]; then
  DEST="$HOME/Applications/Pidstop.app"
  mkdir -p "$HOME/Applications"
  pkill -x Pidstop 2>/dev/null && sleep 1 || true
  rm -rf "$DEST"
  cp -R "$APP" "$DEST"
  echo "✓ installed: $DEST"

  for dir in /opt/homebrew/bin /usr/local/bin "$HOME/.local/bin"; do
    if [ -d "$dir" ] && [ -w "$dir" ]; then
      ln -sf "$DEST/Contents/MacOS/Pidstop" "$dir/pid"
      echo "✓ CLI: $dir/pid"
      break
    fi
  done

  open "$DEST"
fi
