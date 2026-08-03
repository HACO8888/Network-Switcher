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
	<!-- 刻意不是 tw.haco.networkswitcher。
	     那個 id 在這台機器上被系統擋住:任何用它的 App 一啟動就 exit 0,
	     沒有 crash log、沒有任何訊息,連 launchd 都只回報 last exit code = 0。
	     排除過的:簽章(ad-hoc 與 Developer ID 都試過)、公證、LaunchAgent、
	     LaunchServices 重新註冊、背景項目登記(sfltool dumpbtm 顯示 enabled/allowed)、
	     重新開機、系統上重複的 bundle。換一個沒有歷史包袱的 id 就正常。 -->
	<key>CFBundleIdentifier</key><string>tw.haco.netswitcher</string>
	<key>CFBundlePackageType</key><string>APPL</string>
	<key>CFBundleShortVersionString</key><string>1.0</string>
	<key>CFBundleVersion</key><string>1</string>
	<key>LSMinimumSystemVersion</key><string>14.0</string>
	<key>LSUIElement</key><true/>
	<key>CFBundleIconFile</key><string>AppIcon</string>
</dict>
</plist>
EOF

# 有 Developer ID 就用它簽,沒有就退回 ad-hoc。
#
# 兩者的差別不只是「有沒有警告」:ad-hoc 簽的東西沒有穩定身分,
# 沒辦法公證、也沒辦法用 SMAppService 註冊特權服務。
# 但 repo 要對沒有憑證的人也能用,所以是偵測而不是強制。
SIGN_ID="$(security find-identity -v -p codesigning 2>/dev/null |
	sed -n 's/.*"\(Developer ID Application: .*\)"/\1/p' | head -1)"

sign() { # $1=要簽的路徑
	if [ -z "${SIGN_ID:-}" ]; then
		codesign --force --sign - "$1" >/dev/null 2>&1 || true
	else
		# --options runtime 是公證的前提;--timestamp 需要網路。
		codesign --force --options runtime --timestamp \
			--sign "$SIGN_ID" "$1" >/dev/null 2>&1 || {
			echo "  ⚠ 簽章失敗($1)—— 第一次可能會跳鑰匙圈授權,選「總是允許」再重跑"
		}
	fi
}

sign build/networkswitcher-helper
sign build/networkswitcher-forwarder
# App bundle 最後簽 —— 裡面的東西改過之後外層簽章就失效了。
sign "$BUNDLE"

if [ -n "${SIGN_ID:-}" ]; then
	echo "  簽章:$SIGN_ID"
else
	echo "  簽章:ad-hoc(沒有 Developer ID,無法公證)"
fi

echo "✓ 完成:$BUNDLE"
