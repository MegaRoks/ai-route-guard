#!/bin/bash
# Сборка «AI Route Guard.app» без Xcode (нужны только Command Line Tools) и локальная подпись.
#   ./app/build.sh            - собрать в app/build/
#   ./app/build.sh install    - собрать и положить в /Applications (нет прав на запись - в ~/Applications)
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root=$(dirname "$here")
out="$here/build/AI Route Guard.app"
version=$(sed -n 's/^VERSION="\([0-9.]*\)".*/\1/p' "$root/guard.sh")   # версия одна на службу и приложение
[ -n "$version" ] || { echo "В guard.sh не найдена VERSION" >&2; exit 1; }

rm -rf "$out"
mkdir -p "$out/Contents/MacOS" "$out/Contents/Resources"
swiftc -O -swift-version 5 -target "$(uname -m)-apple-macos13.0" \
  -framework AppKit -framework UserNotifications \
  "$here/main.swift" -o "$out/Contents/MacOS/AIRouteGuard"

cp "$root/guard.sh" "$root/install.sh" "$root/uninstall.sh" "$root/status.sh" "$root/local.ai-route-guard.plist" "$out/Contents/Resources/"

# Иконка рисуется кодом (app/icon.swift) и собирается в .icns
icondir="$here/build/icon"
mkdir -p "$icondir"
swift "$here/icon.swift" "$icondir" >/dev/null
iconutil -c icns "$icondir/AppIcon.iconset" -o "$out/Contents/Resources/AppIcon.icns"

cat > "$out/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>local.ai-route-guard.menubar</string>
  <key>CFBundleName</key><string>AI Route Guard</string>
  <key>CFBundleDisplayName</key><string>AI Route Guard</string>
  <key>CFBundleExecutable</key><string>AIRouteGuard</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$version</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
  <key>NSAppleEventsUsageDescription</key>
  <string>Чтобы переподключать другой VPN и устанавливать службу маршрутов.</string>
</dict>
</plist>
PLIST

codesign --force --sign - --identifier local.ai-route-guard.menubar "$out"
codesign --verify --verbose=1 "$out"
echo "Собрано: $out"

if [ "${1:-}" = "install" ]; then
  # /Applications доступна на запись пользователям из группы admin; иначе - ~/Applications
  dest=/Applications; [ -w "$dest" ] || { dest="$HOME/Applications"; mkdir -p "$dest"; }
  pkill -x AIRouteGuard 2>/dev/null || true
  rm -rf "$dest/AI Route Guard.app"
  cp -R "$out" "$dest/"
  echo "Установлено: $dest/AI Route Guard.app"
  open "$dest/AI Route Guard.app"
fi
