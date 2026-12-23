#!/bin/bash
# 編譯特權助手與選單列 App。
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="Network Switcher"
BUNDLE="build/$APP_NAME.app"
VERSION="1.1.1"

# 一定要指定最低系統版本。不指定的話 swiftc 用**編譯這台的版本**當下限 ——
# 在 macOS 27 上編出來的程式,別人的 14、15、26 全都打不開,而 Info.plist 還寫著支援 14。
MIN_MACOS=14.0
# 平常只編本機的架構(快);打包給別人用時 package.sh 會要求兩種都編。
ARCHS="${ARCHS:-$(uname -m)}"

compile() { # $1=輸出  其餘=swiftc 的參數
	local out="$1" slices=()
	shift
	for arch in $ARCHS; do
		swiftc -O -target "$arch-apple-macos$MIN_MACOS" "$@" -o "$out.$arch"
		slices+=("$out.$arch")
	done
	lipo -create "${slices[@]}" -output "$out"
	rm -f "${slices[@]}"
}

rm -rf build
mkdir -p "$BUNDLE/Contents/MacOS" "$BUNDLE/Contents/Resources"

echo "→ 產生圖示"
swiftc -O Sources/IconGen/main.swift -o build/icongen
build/icongen build
iconutil -c icns build/AppIcon.iconset -o "$BUNDLE/Contents/Resources/AppIcon.icns"

echo "→ 編譯特權助手"
compile build/networkswitcher-helper Sources/Helper/*.swift

echo "→ 編譯轉發器"
compile build/networkswitcher-forwarder Sources/Forwarder/main.swift

echo "→ 編譯選單列 App"
compile "$BUNDLE/Contents/MacOS/$APP_NAME" -parse-as-library Sources/App/*.swift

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
	<key>CFBundleShortVersionString</key><string>$VERSION</string>
	<key>CFBundleVersion</key><string>$VERSION</string>
	<key>LSMinimumSystemVersion</key><string>$MIN_MACOS</string>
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
