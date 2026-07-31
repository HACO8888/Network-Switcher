#!/bin/bash
# 編譯特權助手與選單列 App。
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="Network Switcher"
BUNDLE="build/$APP_NAME.app"

rm -rf build
mkdir -p "$BUNDLE/Contents/MacOS" "$BUNDLE/Contents/Resources"

echo "→ 產生圖示"
swiftc -O Sources/IconGen/main.swift -o build/icongen
build/icongen build
iconutil -c icns build/AppIcon.iconset -o "$BUNDLE/Contents/Resources/AppIcon.icns"
cp build/Resources/mode-*.png "$BUNDLE/Contents/Resources/"

echo "→ 編譯特權助手"
swiftc -O Sources/Helper/*.swift -o build/networkswitcher-helper

echo "→ 編譯轉發器"
swiftc -O Sources/Forwarder/main.swift -o build/networkswitcher-forwarder

echo "→ 編譯選單列 App"
swiftc -O -parse-as-library Sources/App/NetworkSwitcherApp.swift -o "$BUNDLE/Contents/MacOS/$APP_NAME"

cat > "$BUNDLE/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleName</key><string>$APP_NAME</string>
	<key>CFBundleDisplayName</key><string>$APP_NAME</string>
	<key>CFBundleExecutable</key><string>$APP_NAME</string>
	<key>CFBundleIdentifier</key><string>tw.haco.networkswitcher</string>
	<key>CFBundlePackageType</key><string>APPL</string>
	<key>CFBundleShortVersionString</key><string>1.0</string>
	<key>CFBundleVersion</key><string>1</string>
	<key>LSMinimumSystemVersion</key><string>13.0</string>
	<key>LSUIElement</key><true/>
	<key>CFBundleIconFile</key><string>AppIcon</string>
</dict>
</plist>
EOF

# 沒有 Developer ID 也要簽 — ad-hoc 簽章讓 Gatekeeper 願意執行本機編譯的程式。
codesign --force --sign - "$BUNDLE" >/dev/null 2>&1 || true
codesign --force --sign - build/networkswitcher-helper >/dev/null 2>&1 || true
codesign --force --sign - build/networkswitcher-forwarder >/dev/null 2>&1 || true

echo "✓ 完成:$BUNDLE"
