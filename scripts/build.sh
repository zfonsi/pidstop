#!/bin/bash
# Baut build/Portier.app (Release). Mit --install wird die App nach ~/Applications kopiert,
# der `portier`-Befehl verlinkt und die App gestartet.
set -euo pipefail
cd "$(dirname "$0")/.."

APP="build/Portier.app"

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
cp "$(swift build -c release --show-bin-path)/Portier" "$APP/Contents/MacOS/Portier"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
codesign --force --sign - --timestamp=none "$APP" >/dev/null
echo "✓ $APP"

if [ "${1:-}" = "--install" ]; then
  DEST="$HOME/Applications/Portier.app"
  mkdir -p "$HOME/Applications"
  pkill -x Portier 2>/dev/null || true
  rm -rf "$DEST"
  cp -R "$APP" "$DEST"
  echo "✓ installiert: $DEST"

  for dir in /opt/homebrew/bin /usr/local/bin "$HOME/.local/bin"; do
    if [ -d "$dir" ] && [ -w "$dir" ]; then
      ln -sf "$DEST/Contents/MacOS/Portier" "$dir/portier"
      echo "✓ CLI: $dir/portier"
      break
    fi
  done

  open "$DEST"
fi
