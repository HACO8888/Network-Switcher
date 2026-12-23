#!/bin/bash
# 在跳板主機上跑這支 —— 把一台乾淨的 Linux 準備成 sshuttle 的跳板。
#
# 平常不必自己跑,`./quick-install.sh` 會代勞。要單獨跑的話:
#
#   ssh root@你的主機 bash -s -- "$(cat ~/.ssh/id_ed25519.pub)" < server/setup-relay.sh
#
# 加 --keep-password 就只放金鑰、不關密碼登入。
#
# sshuttle 的需求其實只有兩個:能 SSH 進去、遠端有 python3。
# 這支腳本負責的是「確認這兩件事成立」,以及把 SSH 收緊到只剩金鑰登入。
set -uo pipefail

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

print_divider() {
	local label="${1:-}"
	local width="${COLUMNS:-$(tput cols 2>/dev/null || echo 72)}"
	local fill
	if [ -n "$label" ]; then
		printf -v fill '%*s' $((width - ${#label} - 6)) ''
		printf '%b━━━━[%s]%s%b\n' "$_CLI_PURPLE" "$label" "${fill// /━}" "$_CLI_NC"
	else
		printf -v fill '%*s' "$width" ''
		printf '%b%s%b\n' "$_CLI_PURPLE" "${fill// /━}" "$_CLI_NC"
	fi
}

KEEP_PASSWORD=0
if [ "${1:-}" = "--keep-password" ]; then
	KEEP_PASSWORD=1
	shift
fi
# 要收「剩下的全部參數」,不能只收 $1:ssh 會把指令用空白接成一串再交給遠端的 shell 拆開,
# 引號到不了這裡。只收 $1 的話拿到的是 `ssh-ed25519` 這幾個字 —— 原本就是這樣,
# 於是寫進一行沒用的公鑰,接著看到 authorized_keys 不是空的就把密碼登入關掉,
# 主機從此誰都進不去。
PUBKEY="$*"

echo ""
print_divider "Network Switcher 跳板主機設定"
echo ""

[ "$(id -u)" = 0 ] || { log_error "請用 root 執行"; exit 1; }

# ── python3 ────────────────────────────────────────────────────────────
# sshuttle 會把自己的伺服器端程式碼送過來,用遠端的 python3 執行。
# 沒有它整個跳板就不成立,而錯誤訊息只會是一句含糊的 "broken pipe"。
log_info "檢查 python3"
if command -v python3 >/dev/null 2>&1; then
	log_success "python3 $(python3 -V 2>&1 | awk '{print $2}')"
else
	log_info "沒有 python3,安裝中…"
	if command -v apt-get >/dev/null 2>&1; then
		{ LC_ALL=C DEBIAN_FRONTEND=noninteractive apt-get update -qq &&
			LC_ALL=C DEBIAN_FRONTEND=noninteractive apt-get install -y -qq python3; } >/dev/null
	elif command -v dnf >/dev/null 2>&1; then
		dnf install -y -q python3 >/dev/null
	elif command -v apk >/dev/null 2>&1; then
		apk add --quiet python3 >/dev/null
	else
		log_error "認不出套件管理員,請自己裝 python3"
		exit 1
	fi
	command -v python3 >/dev/null 2>&1 &&
		log_success "python3 已安裝" || { log_error "python3 安裝失敗"; exit 1; }
fi

# ── 金鑰 ───────────────────────────────────────────────────────────────
echo ""
log_info "設定 SSH 金鑰"
if [ -z "$PUBKEY" ]; then
	log_warn "沒有帶公鑰參數,跳過"
	log_info "之後補:${_CLI_BLUE}ssh-copy-id root@這台${_CLI_NC}"
elif ! printf '%s\n' "$PUBKEY" | ssh-keygen -lf /dev/stdin >/dev/null 2>&1; then
	log_error "這不是一把有效的公鑰,什麼都沒改:${PUBKEY:0:40}"
	exit 1
else
	mkdir -p ~/.ssh && chmod 700 ~/.ssh
	touch ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys
	if grep -qF "$PUBKEY" ~/.ssh/authorized_keys 2>/dev/null; then
		log_success "這把金鑰已經在 authorized_keys 裡"
	else
		# 最後一行沒有換行的話,直接接上去會把兩把金鑰黏成一行,兩把都失效。
		[ -s ~/.ssh/authorized_keys ] && [ -n "$(tail -c 1 ~/.ssh/authorized_keys)" ] && echo >> ~/.ssh/authorized_keys
		printf '%s\n' "$PUBKEY" >> ~/.ssh/authorized_keys
		log_success "金鑰已加入"
	fi
fi

# ── SSH 設定 ───────────────────────────────────────────────────────────
#
# 只在「已經有金鑰可用」時才關掉密碼登入。順序反過來的話,
# 一旦公鑰沒帶成功,你就把自己鎖在門外了 —— 而這台正是你用來繞過封鎖的機器。
echo ""
log_info "收緊 SSH"
SSHD_DROPIN=/etc/ssh/sshd_config.d/99-network-switcher.conf
if [ "$KEEP_PASSWORD" = 1 ]; then
	log_info "先不關密碼登入,等確認金鑰登得進來再說"
elif ssh-keygen -lf ~/.ssh/authorized_keys >/dev/null 2>&1; then
	mkdir -p /etc/ssh/sshd_config.d
	cat > "$SSHD_DROPIN" <<'EOF'
# Network Switcher 跳板主機
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin prohibit-password
# sshuttle 的連線會閒置,沒有這兩行會被中間設備靜默斷掉,
# 症狀是跳板「用一用就掉」。
ClientAliveInterval 30
ClientAliveCountMax 6
EOF
	if sshd -t 2>/dev/null; then
		systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null || true
		log_success "已關閉密碼登入,保留金鑰登入"
	else
		rm -f "$SSHD_DROPIN"
		log_warn "sshd 設定檢查沒過,已還原,維持原設定"
	fi
else
	log_warn "authorized_keys 裡沒有有效的金鑰,不動 SSH 設定"
	log_info "先讓金鑰登入能用,再重跑這支腳本"
fi

# ── 轉發 ───────────────────────────────────────────────────────────────
#
# sshuttle 不需要開 IP 轉發(它在使用者空間收發),所以這裡不動核心參數。
# 只確認出得去。
echo ""
log_info "確認這台連得到外面"
if curl -s --max-time 8 -o /dev/null -w '' https://www.google.com 2>/dev/null; then
	log_success "對外連線正常"
else
	log_warn "連不到外面 —— 跳板轉出去的流量也會不通"
fi

echo ""
print_divider
echo ""
log_success "跳板主機準備完成"
echo ""
[ "$KEEP_PASSWORD" = 1 ] && exit 0
echo -e "  回到 Mac,把這台填進 ${_CLI_BLUE}config.sh${_CLI_NC}:"
echo -e "      ${_CLI_GRAY}RELAY_HOST=\"root@$(curl -s --max-time 5 https://api.ipify.org 2>/dev/null || echo '你的IP')\"${_CLI_NC}"
echo ""
echo -e "  然後 ${_CLI_BLUE}./build.sh && sudo ./install.sh${_CLI_NC}"
echo ""
