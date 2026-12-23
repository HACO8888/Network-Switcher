#!/bin/bash
# 打包成可以給別人用的 dmg(build/Network-Switcher-<版本>.dmg)。
#
# 磁碟裡是「編譯好的程式 + 安裝腳本」,不是只有 App:App 要靠常駐的 root 助手才能做事,
# 只把 App 拖進 Applications 什麼都不會發生。原本就是那樣,說明還叫人「到專案目錄裡跑」——
# 而下載 dmg 的人根本沒有專案目錄。
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="Network Switcher"
VOL_NAME="$APP_NAME"
STAGING="build/dmg"
APP="build/$APP_NAME.app"

echo "→ 編譯(Apple Silicon + Intel)"
ARCHS="arm64 x86_64" ./build.sh

VERSION="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$APP/Contents/Info.plist")"
DMG="build/Network-Switcher-$VERSION.dmg"

rm -rf "$STAGING" "$DMG"
mkdir -p "$STAGING/build" "$STAGING/server"
cp -R "$APP" "$STAGING/build/"
cp build/networkswitcher-helper build/networkswitcher-forwarder "$STAGING/build/"
cp quick-install.sh install.sh uninstall.sh protect-tools.sh config.example.sh LICENSE README.md README.en.md "$STAGING/"
cp server/setup-relay.sh "$STAGING/server/"

cat > "$STAGING/先讀我 READ ME.txt" <<'EOF'
Network Switcher
================

【安裝】
打開「終端機」,貼上這一行按 Enter:

    bash "/Volumes/Network Switcher/quick-install.sh"

它會一步一步問,並幫你設定好跳板主機。需要:
  · macOS 14 以上
  · Homebrew(https://brew.sh)
  · 一台能 SSH 進去的 Linux 主機

安裝檔會複製到家目錄的「Network Switcher」資料夾,
設定檔 config.sh 在那裡;移除時在那裡執行 sudo ./uninstall.sh


[Install]
Open Terminal, paste this line and press Return:

    bash "/Volumes/Network Switcher/quick-install.sh"

It walks you through everything, including setting up the relay host.
You need macOS 14+, Homebrew, and a Linux server you can SSH into.

Files are copied to "Network Switcher" in your home folder. Your config.sh
lives there, and so does the uninstaller: sudo ./uninstall.sh

https://github.com/HACO8888/Network-Switcher
EOF

echo "→ 產生 dmg"
hdiutil create \
	-volname "$VOL_NAME" \
	-srcfolder "$STAGING" \
	-ov -format UDZO \
	"$DMG" >/dev/null

rm -rf "$STAGING"

# dmg 也要簽。公證是對 dmg 做的,而公證前提是它由 Developer ID 簽過。
SIGN_ID="$(security find-identity -v -p codesigning 2>/dev/null |
	sed -n 's/.*"\(Developer ID Application: .*\)"/\1/p' | head -1)"

if [ -z "${SIGN_ID:-}" ]; then
	codesign --force --sign - "$DMG" >/dev/null 2>&1 || true
	echo "  簽章:ad-hoc(沒有 Developer ID,別人下載會被 Gatekeeper 擋)"
else
	codesign --force --timestamp --sign "$SIGN_ID" "$DMG" >/dev/null 2>&1
	echo "  簽章:$SIGN_ID"

	# 存過 notary 憑證就順手公證。沒存過只印指令 —— 那一行帶 app 專用密碼,
	# 不該由腳本代跑,也不該出現在任何紀錄裡。
	if xcrun notarytool history --keychain-profile notary >/dev/null 2>&1; then
		echo "  公證中(通常一到三分鐘)…"
		if xcrun notarytool submit "$DMG" --keychain-profile notary \
			--wait --timeout 15m 2>&1 | tail -2 | grep -q 'status: Accepted'; then
			# 票據要釘在 dmg 與 App 兩邊:使用者可能直接跑掛載後的 App,
			# 也可能拖進 Applications 之後才第一次執行,兩條路都要能離線驗證。
			xcrun stapler staple "$DMG" >/dev/null 2>&1
			xcrun stapler staple "$APP" >/dev/null 2>&1
			echo "  公證:Accepted,票據已釘上"
		else
			echo "  ⚠ 公證沒過 —— 用這個看原因:"
			echo "      xcrun notarytool log <submission-id> --keychain-profile notary"
		fi
	else
		echo "  公證:跳過(還沒存憑證)"
		echo "    xcrun notarytool store-credentials notary \\"
		echo "      --apple-id <你的 Apple ID> --team-id <你的 Team ID> --password <app 專用密碼>"
	fi
fi

SIZE="$(du -h "$DMG" | awk '{print $1}')"
echo "✓ 完成:$DMG ($SIZE)"
