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

# 沒有 Developer ID 也要簽 — ad-hoc 簽章讓 Gatekeeper 願意執行本機編譯的程式。
codesign --force --sign - "$DMG" >/dev/null 2>&1 || true

SIZE="$(du -h "$DMG" | awk '{print $1}')"
echo "✓ 完成:$DMG ($SIZE)"
