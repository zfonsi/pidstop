#!/bin/bash
# Baut build/Pidstop.app (Release). Mit --install wird die App nach ~/Applications kopiert,
# der `pid`-Befehl verlinkt und die App gestartet.
set -euo pipefail
cd "$(dirname "$0")/.."

APP="build/Pidstop.app"

echo "→ swift build (release)"
swift build -c release

if [ ! -f Resources/AppIcon.icns ]; then
  echo "→ App-Icon erzeugen"
  rm -rf build/AppIcon.iconset
  swift scripts/make-icon.swift build/AppIcon.iconset
  iconutil -c icns build/AppIcon.iconset -o Resources/AppIcon.icns
fi

echo "→ Bundle zusammenbauen"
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
  echo "✓ installiert: $DEST"

  for dir in /opt/homebrew/bin /usr/local/bin "$HOME/.local/bin"; do
    if [ -d "$dir" ] && [ -w "$dir" ]; then
      ln -sf "$DEST/Contents/MacOS/Pidstop" "$dir/pid"
      echo "✓ CLI: $dir/pid"
      break
    fi
  done

  open "$DEST"
fi
