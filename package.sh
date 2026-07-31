#!/bin/bash
# 打包成 dmg。
#
# 這個 dmg 只裝 App 本身。特權元件(helper、轉發器、LaunchDaemon)還是要跑
# install.sh —— 沒有 Developer ID 就沒辦法用 SMAppService 註冊特權服務,
# 所以 dmg 裡附一份說明,拖進 /Applications 之後仍需一次 sudo。
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="Network Switcher"
VOL_NAME="$APP_NAME"
STAGING="build/dmg"
DMG="build/$APP_NAME.dmg"
APP="build/$APP_NAME.app"

[ -d "build/$APP_NAME.app" ] || { echo "還沒編譯。先跑:./build.sh"; exit 1; }

rm -rf "$STAGING" "$DMG"
mkdir -p "$STAGING"

cp -R "build/$APP_NAME.app" "$STAGING/"
ln -s /Applications "$STAGING/Applications"

# 拖進 Applications 不等於裝好 —— 使用者一定會漏掉這步,所以寫在磁碟上。
cat > "$STAGING/先讀我.txt" <<'EOF'
Network Switcher
================

1. 把「Network Switcher」拖到 Applications。

2. 這一步不能省 —— 開一個終端機,到專案目錄裡跑:

       cp config.example.sh config.sh
       $EDITOR config.sh
       sudo ./install.sh

   App 本身不需要特權,但它靠一支常駐的 root 助手來改系統 DNS
   與開關跳板。那支助手要用 install.sh 註冊成 LaunchDaemon。

   沒有 Developer ID 簽章就沒辦法用 SMAppService 自動註冊,
   所以這一次 sudo 省不掉。裝完之後切換模式完全不需要密碼。

3. 跳板功能還需要:

       brew install sshuttle

移除:sudo ./uninstall.sh
說明:https://github.com/HACO8888/Network-Switcher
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
		echo "      --apple-id <你的 Apple ID> --team-id BMRNGRW6CG --password <app 專用密碼>"
	fi
fi

SIZE="$(du -h "$DMG" | awk '{print $1}')"
echo "✓ 完成:$DMG ($SIZE)"
