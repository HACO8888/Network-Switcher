#!/bin/bash
# 一行安裝(或更新)Network Switcher:
#
#   bash -c "$(curl -fsSL https://raw.githubusercontent.com/HACO8888/Network-Switcher/main/get.sh)"
#
# 下載最新版的 dmg、確認是我們簽的而且 Apple 公證過,再交給裡面的 quick-install.sh。
# 後面可以接它的參數,例如 `… get.sh)" -- root@203.0.113.10`。
#
# 不要改成 `curl … | bash`:那樣 stdin 是腳本自己,安裝途中要問的問題全都讀不到鍵盤。
set -uo pipefail

REPO="HACO8888/Network-Switcher"
TEAM_ID="BMRNGRW6CG"

# 整支包在函式裡,最後一行才執行。下載到一半斷線的話,執行的是「半支腳本」——
# 那會停在某個不該停的地方。這樣寫,沒下載完就什麼都不會發生。
main() {
	local red='\033[0;31m' green='\033[0;32m' cyan='\033[0;36m' nc='\033[0m'
	info() { echo -e "${cyan}[i]${nc} $*"; }
	ok() { echo -e "${green}[✓]${nc} $*"; }
	die() { echo -e "${red}[✗]${nc} $*"; exit 1; }

	[ "$(uname)" = Darwin ] || die "這是 macOS 的程式"
	[ "$(sw_vers -productVersion | cut -d. -f1)" -ge 14 ] || die "需要 macOS 14 以上"
	[ "$(id -u)" != 0 ] || die "不要用 sudo 跑,需要密碼的時候會自己問"

	# TMP 不能是 local:結束時的清理是在函式外面跑的。
	TMP="$(mktemp -d)" || die "建立暫存目錄失敗"
	trap 'hdiutil detach -quiet "$TMP/mnt" 2>/dev/null; rm -rf "$TMP"' EXIT

	local tag version dmg
	tag="$(curl -fsSLI -o /dev/null -w '%{url_effective}' "https://github.com/$REPO/releases/latest")" ||
		die "連不到 GitHub"
	tag="${tag##*/}"
	version="${tag#v}"
	[[ "$version" =~ ^[0-9]+(\.[0-9]+)+$ ]] || die "找不到最新版本"
	dmg="Network-Switcher-$version.dmg"

	info "下載 $version"
	curl -fL --progress-bar -o "$TMP/$dmg" "https://github.com/$REPO/releases/download/$tag/$dmg" || die "下載失敗"

	# 接下來會用管理者權限安裝裡面的東西,所以先確認來源。
	# 只比對 GitHub 上的雜湊沒有意義 —— 換得掉檔案的人也換得掉雜湊;簽章才換不掉。
	codesign --verify -R="anchor apple generic and certificate leaf[subject.OU] = \"$TEAM_ID\"" "$TMP/$dmg" 2>/dev/null ||
		die "簽章不對,這個檔案不是我們發佈的,已停止"
	spctl -a -t install "$TMP/$dmg" 2>/dev/null || die "沒有通過 Apple 的公證檢查,已停止"
	ok "簽章與公證都正確"

	mkdir "$TMP/mnt"
	hdiutil attach -quiet -readonly -nobrowse -mountpoint "$TMP/mnt" "$TMP/$dmg" || die "打不開安裝檔"
	bash "$TMP/mnt/quick-install.sh" "$@"
}
main "$@"
