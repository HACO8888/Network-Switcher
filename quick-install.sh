#!/bin/bash
# Network Switcher 快速安裝 —— 從一台剛開好的 Linux 主機,到選單列上能用。
#
#   ./quick-install.sh                        一步一步問
#   ./quick-install.sh root@203.0.113.10      直接指定跳板主機
#
# 做的事:檢查 Mac 上的工具 → 準備 SSH 金鑰 → 設定跳板主機 → 產生 config.sh → 安裝。
# 每一步做過就跳過,中途失敗修好之後重跑就行。
set -uo pipefail
cd "$(dirname "$0")" || exit 1

_CLI_RED='\033[0;31m'
_CLI_GREEN='\033[0;32m'
_CLI_YELLOW='\033[0;33m'
_CLI_BLUE='\033[0;34m'
_CLI_PURPLE='\033[0;35m'
_CLI_CYAN='\033[0;36m'
_CLI_GRAY='\033[0;90m'
_CLI_NC='\033[0m'

log_info()    { echo -e "${_CLI_CYAN}[i]${_CLI_NC} $*"; }
log_success() { echo -e "${_CLI_GREEN}[✓]${_CLI_NC} $*"; }
log_warn()    { echo -e "${_CLI_YELLOW}[!]${_CLI_NC} $*"; }
log_error()   { echo -e "${_CLI_RED}[✗]${_CLI_NC} $*"; }
die()         { log_error "$1"; [ -n "${2:-}" ] && log_info "$2"; echo ""; exit 1; }

print_divider() {
	local label="${1:-}" width fill
	width="${COLUMNS:-$(tput cols 2>/dev/null || echo 72)}"
	if [ -n "$label" ]; then
		printf -v fill '%*s' $((width > ${#label} + 6 ? width - ${#label} - 6 : 1)) ''
		printf '%b━━━━[%s]%s%b\n' "$_CLI_PURPLE" "$label" "${fill// /━}" "$_CLI_NC"
	else
		printf -v fill '%*s' "$width" ''
		printf '%b%s%b\n' "$_CLI_PURPLE" "${fill// /━}" "$_CLI_NC"
	fi
}
step() { echo ""; print_divider "$1"; echo ""; }

ASSUME_YES=0
SKIP_INSTALL=0
DOH_URL="" DOH_HOST="" DOH_IP=""
RELAY_KEY="$HOME/.ssh/id_ed25519"
RELAY_HOST=""

usage() {
	cat <<USAGE
用法:./quick-install.sh [選項] [使用者@跳板主機]

  --key <路徑>       SSH 私鑰(預設 ~/.ssh/id_ed25519,沒有會幫你產一把)
  --doh-url <網址>   加密 DNS 端點(預設 https://1.1.1.1/dns-query)
  --yes              全部用預設值,不問問題
  --relay-only       只設定跳板主機與 config.sh,不安裝
  -h, --help         這份說明
USAGE
}

while [ $# -gt 0 ]; do
	case "$1" in
		--key|--doh-url)
			[ $# -ge 2 ] || die "$1 後面要接一個值"
			if [ "$1" = --key ]; then RELAY_KEY="$2"; else DOH_URL="$2"; fi
			shift 2 ;;
		--yes) ASSUME_YES=1; shift ;;
		--relay-only) SKIP_INSTALL=1; shift ;;
		-h|--help) usage; exit 0 ;;
		-*) usage; die "不認識的選項 $1" ;;
		*) RELAY_HOST="$1"; shift ;;
	esac
done

ask() { # $1=問題 $2=預設值;答案印到 stdout
	local answer=""
	if [ "$ASSUME_YES" = 0 ]; then read -r -p "    $1${2:+ [$2]}:" answer < /dev/tty || true; fi
	printf '%s' "${answer:-$2}"
}
confirm() { # $1=問題,預設是
	[ "$ASSUME_YES" = 1 ] && return 0
	local answer=""
	read -r -p "    $1 [Y/n]:" answer < /dev/tty || true
	case "$answer" in [Nn]*) return 1 ;; *) return 0 ;; esac
}

CURRENT=""
install_now() {
	step "安裝"
	if [ "$PREBUILT" = 0 ]; then
		log_info "編譯中(約一分鐘)"
		./build.sh || die "編譯失敗"
	fi
	log_info "接下來需要這台 Mac 的管理者密碼"
	sudo ./install.sh || die "安裝沒有完成"

	echo ""
	print_divider
	echo ""
	log_success "裝好了,選單列右側會出現路牌圖示"
	echo -e "  跳板主機:  ${_CLI_CYAN}${RELAY_HOST:-$CURRENT}${_CLI_NC}"
	echo -e "  設定檔:    ${_CLI_BLUE}$PWD/config.sh${_CLI_NC} ${_CLI_GRAY}(改完重跑 sudo ./install.sh)${_CLI_NC}"
	echo -e "  移除:      ${_CLI_GRAY}sudo ./uninstall.sh${_CLI_NC}"
	echo ""
}

[ "$(uname)" = Darwin ] || die "這支要在 Mac 上跑,它會自己連去設定跳板主機"
# 整支用 root 跑的話,金鑰會產在 root 的家目錄,Homebrew 也會拒絕執行。
[ "$(id -u)" != 0 ] || die "不要用 sudo 跑" "需要管理者密碼的那一步會自己問"

# 從 dmg 執行時目前目錄是唯讀的,config.sh 寫不進去 —— 搬到家目錄再繼續。
if ! [ -w . ]; then
	DEST="$HOME/Network Switcher"
	log_info "安裝檔在唯讀磁碟上,複製到 ${_CLI_BLUE}$DEST${_CLI_NC}"
	# 先清掉舊的程式:直接蓋上去的話,新版已經拿掉的檔案會留在 App 裡面,簽章就壞了。
	# 只刪 build,使用者的 config.sh 不動。
	rm -rf "${DEST:?}/build"
	mkdir -p "$DEST" && cp -R ./ "$DEST/" || die "複製失敗"
	cd "$DEST" || exit 1
fi

# ── 1. Mac 上的工具 ────────────────────────────────────────────────────
step "1/3 檢查這台 Mac"
[ "$(sw_vers -productVersion | cut -d. -f1)" -ge 14 ] || die "需要 macOS 14 以上"
PREBUILT=0
if [ -x build/networkswitcher-helper ] && [ -d "build/Network Switcher.app" ]; then
	PREBUILT=1
	log_success "有編譯好的程式"
elif [ "$SKIP_INSTALL" = 0 ]; then
	xcode-select -p >/dev/null 2>&1 || die "要從原始碼編譯,但沒有 Xcode Command Line Tools" "先跑 xcode-select --install,裝完再重跑這支"
	log_success "會從原始碼編譯"
fi

BREW="$(command -v brew || ls /opt/homebrew/bin/brew /usr/local/bin/brew 2>/dev/null | head -1)"
has() { [ -x "/opt/homebrew/bin/$1" ] || [ -x "/usr/local/bin/$1" ]; }
NEED=()
has sshuttle || NEED+=(sshuttle)
has wireguard-go && has wg || NEED+=(wireguard-go wireguard-tools)
if [ ${#NEED[@]} -eq 0 ]; then
	log_success "sshuttle 與 WireGuard 工具都有了"
else
	[ -n "$BREW" ] || die "需要 Homebrew 來安裝:${NEED[*]}" "到 https://brew.sh 裝好再重跑這支"
	log_info "還缺:${NEED[*]}(WireGuard 是選用的,sshuttle 是跳板必要的)"
	if confirm "用 Homebrew 安裝?"; then
		"$BREW" install "${NEED[@]}" || log_warn "有些沒裝成功"
	fi
	has sshuttle && log_success "sshuttle 可用" || die "沒有 sshuttle,跳板開不起來" "brew install sshuttle"
fi

# ── 更新 ───────────────────────────────────────────────────────────────
# 裝過的人再跑一次多半是要更新,不該從頭問一輪。要換主機的話選 n,或直接把新主機寫在後面。
if [ -f config.sh ] && [ -z "$RELAY_HOST" ] && [ "$SKIP_INSTALL" = 0 ]; then
	CURRENT="$(. ./config.sh >/dev/null 2>&1; printf '%s' "${RELAY_HOST:-}")"
	if [ -n "$CURRENT" ] && confirm "沿用現在的設定(跳板 $CURRENT)?"; then
		install_now
		exit 0
	fi
fi

# ── 2. 金鑰 ────────────────────────────────────────────────────────────
step "2/3 設定跳板主機"
if [ -z "$RELAY_HOST" ]; then
	log_info "需要一台待在會擋你的網路之外的主機。各種 Linux 都行,Windows 與 NAS 也有現成的裝法:"
	log_info "https://github.com/HACO8888/Network-Switcher/blob/main/docs/relay-host-setup.md"
	RELAY_HOST="$(ask "跳板主機(例如 root@203.0.113.10)" "")"
fi
case "$RELAY_HOST" in *@*) ;; ?*) RELAY_HOST="root@$RELAY_HOST" ;; esac
# 跟 helper 的 Upstream.validate 同一條規則:這個值會變成 root 執行的 ssh 參數。
[[ "$RELAY_HOST" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*@[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?(:[0-9]{1,5})?$ ]] ||
	die "跳板主機要寫成 使用者@位址 或 使用者@位址:埠,例如 root@203.0.113.10"
# ssh 不認得「主機:埠」,要拆開用 -p。
SSH_TARGET="${RELAY_HOST%:*}"
SSH_PORT=22
case "$RELAY_HOST" in *:*) SSH_PORT="${RELAY_HOST##*:}" ;; esac
[[ "$RELAY_KEY" =~ ^/[^[:space:]\"\'\`\$\\]+$ ]] || die "金鑰要寫完整路徑,不能含空白或引號:$RELAY_KEY"

if [ ! -f "$RELAY_KEY" ]; then
	log_info "還沒有 SSH 金鑰,產一把放在 $RELAY_KEY"
	mkdir -p "$(dirname "$RELAY_KEY")" && chmod 700 "$(dirname "$RELAY_KEY")"
	ssh-keygen -q -t ed25519 -N "" -C "network-switcher" -f "$RELAY_KEY" || die "產生金鑰失敗"
fi
# 背景的助手沒有人可以輸入通行碼,這種金鑰它用不了 —— 現在講,好過裝完才發現開不起來。
ssh-keygen -y -P "" -f "$RELAY_KEY" >/dev/null 2>&1 ||
	die "$RELAY_KEY 有設通行碼,背景服務沒辦法用" "用 --key 指定另一個路徑,會幫你產一把專用的"
[ -f "$RELAY_KEY.pub" ] || ssh-keygen -y -P "" -f "$RELAY_KEY" > "$RELAY_KEY.pub"
PUBKEY="$(cat "$RELAY_KEY.pub")"
log_success "金鑰 ${_CLI_BLUE}$RELAY_KEY${_CLI_NC}"

key_login() { # 只准用這把金鑰登入,成功才算數
	ssh -n -i "$RELAY_KEY" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=10 \
		-o ControlPath=none -o StrictHostKeyChecking=accept-new -p "$SSH_PORT" "$SSH_TARGET" "${1:-true}" 2>/dev/null
}
remote_setup() { # 其餘參數交給 setup-relay.sh;公鑰裡的空白會被遠端 shell 拆開,那支會接回來
	ssh -i "$RELAY_KEY" -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new \
		-p "$SSH_PORT" "$SSH_TARGET" sh -s -- "$@" < server/setup-relay.sh
}

if key_login; then
	log_success "已經能用金鑰登入 $RELAY_HOST"
else
	log_info "把金鑰放上主機(會問一次 $RELAY_HOST 的密碼)"
	remote_setup --keep-password "$PUBKEY" || die "設定跳板主機失敗" "確認位址、密碼,以及 22 埠連得到"
	key_login || die "金鑰放上去了卻登不進去,密碼登入維持原狀" "主機端看 /var/log/auth.log 或 journalctl -u ssh"
	log_success "金鑰登入成功"
fi

key_login 'command -v python3' >/dev/null || {
	log_info "主機上沒有 python3,安裝中"
	remote_setup --keep-password "$PUBKEY" >/dev/null
	key_login 'command -v python3' >/dev/null || die "主機上裝不了 python3,請手動安裝"
}
log_success "主機上有 python3"

# 到這裡金鑰登入已經實際驗證過,關掉密碼才不會把人鎖在門外。
if [ "$(key_login 'id -u')" = 0 ]; then
	if key_login 'grep -rqs "Network Switcher" /etc/ssh/sshd_config /etc/ssh/sshd_config.d'; then
		log_success "SSH 已經收緊過"
	elif [ "$ASSUME_YES" = 1 ]; then
		# --yes 是「用預設值」,不是「同意更動主機的登入方式」。
		log_info "沒有更動主機的登入方式(要關掉密碼登入,不加 --yes 重跑一次)"
	elif confirm "關掉這台的密碼登入,只留金鑰?(建議;其他人也用密碼登入這台的話選 n)"; then
		remote_setup "$PUBKEY" >/dev/null && key_login &&
			log_success "已關掉密碼登入" || log_warn "沒有完成,請手動檢查主機的 SSH 設定"
	fi
fi

# ── 3. 設定檔 ──────────────────────────────────────────────────────────
step "3/3 產生設定"
WRITE=1
if [ -f config.sh ]; then
	confirm "已經有 config.sh,要用新的設定覆蓋嗎?(舊的會備份)" || WRITE=0
	[ "$WRITE" = 0 ] || cp config.sh "config.sh.bak.$(date +%Y%m%d%H%M%S)"
fi
if [ "$WRITE" = 1 ]; then
	if [ -z "$DOH_URL" ]; then
		log_info "加密 DNS 端點。沒有自架的話直接按 Enter 用 Cloudflare;"
		log_info "會擋公開 DNS 的網路(例如校園)要自架才可靠,之後改 config.sh 就行"
		DOH_URL="$(ask "DoH 網址" "https://1.1.1.1/dns-query")"
	fi
	[[ "$DOH_URL" =~ ^https://[^[:space:]\"\'\`\$\\]+$ ]] || die "DoH 網址要以 https:// 開頭:$DOH_URL"
	DOH_HOST="${DOH_URL#https://}"; DOH_HOST="${DOH_HOST%%[/:?]*}"
	if [[ "$DOH_HOST" =~ ^[0-9.]+$ ]]; then
		DOH_IP="$DOH_HOST"
	else
		DOH_IP="$(dig +short +time=3 +tries=2 "$DOH_HOST" A | grep -E '^[0-9.]+$' | head -1)"
		DOH_IP="$(ask "$DOH_HOST 的 IP" "$DOH_IP")"
	fi
	[[ "$DOH_IP" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || die "查不到 $DOH_HOST 的 IP"
	(umask 077; cat > config.sh <<CONFIG
# 由 quick-install.sh 產生。每一項的說明見 config.example.sh。
RELAY_HOST="$RELAY_HOST"
RELAY_KEY="$RELAY_KEY"
DOH_URL="$DOH_URL"
DOH_HOST="$DOH_HOST"
DOH_IP="$DOH_IP"
DOH_FALLBACK=""
CONFIG
	) || die "寫不進 config.sh"
	log_success "已寫入 config.sh"
fi

# ── 4. 安裝 ────────────────────────────────────────────────────────────
if [ "$SKIP_INSTALL" = 1 ]; then
	echo ""
	log_success "跳板主機準備完成"
	log_info "接著安裝:./build.sh && sudo ./install.sh"
	echo ""
	exit 0
fi
install_now
