#!/bin/bash
# 驗證 WARP 與自家跳板的分流是否照設計走。
#
#   一般流量  → WARP
#   Tailscale 控制平面 + 指定目的地 → 跳板 203.0.113.10
#   tailnet 內部(100.64/10、fd7a::/48) → 直連
#
# 只讀不寫,任何一項不通就回傳 1。

set -uo pipefail

_CLI_RED='\033[0;31m'
_CLI_GREEN='\033[0;32m'
_CLI_YELLOW='\033[0;33m'
_CLI_BLUE='\033[0;34m'
_CLI_PURPLE='\033[0;35m'
_CLI_CYAN='\033[0;36m'
_CLI_GRAY='\033[0;90m'
_CLI_NC='\033[0m'

_CLI_CHECK="${_CLI_GREEN}[✓]${_CLI_NC}"
_CLI_CROSS="${_CLI_RED}[✗]${_CLI_NC}"
_CLI_WARN="${_CLI_YELLOW}[!]${_CLI_NC}"
_CLI_INFO="${_CLI_CYAN}[i]${_CLI_NC}"

FAILURES=0

log_info()    { echo -e "$_CLI_INFO $*"; }
log_success() { echo -e "$_CLI_CHECK $*"; }
log_warn()    { echo -e "$_CLI_WARN $*"; }
log_error()   { echo -e "$_CLI_CROSS $*"; FAILURES=$((FAILURES + 1)); }

print_divider() {
	local color="${1:-$_CLI_PURPLE}" label="${2:-}"
	local width="${COLUMNS:-$(tput cols 2>/dev/null || echo 80)}"
	local fill
	if [[ -n "$label" ]]; then
		printf -v fill '%*s' $((width - ${#label} - 6)) ''
		printf '%b━━━━[%s]%s%b\n' "$color" "$label" "${fill// /━}" "$_CLI_NC"
	else
		printf -v fill '%*s' "$width" ''
		printf '%b%s%b\n' "$color" "${fill// /━}" "$_CLI_NC"
	fi
}

# 分類標題與其下的項目 — 項目縮排四格,由 log_* 自己帶符號。
category() { echo -e "  ${_CLI_CYAN}$1/${_CLI_NC}"; }
item()     { echo -en "    "; }

# derp-map 上所有節點的 IPv4。跟 helper 用的是同一份資料來源,
# 所以這裡驗的是「路由表跟得上 derp-map」,不是驗一份各自維護的清單。
derp_node_ips() {
	local ts
	ts="$(command -v tailscale || echo /usr/local/bin/tailscale)"
	[[ -x "$ts" ]] || return 0
	"$ts" debug derp-map 2>/dev/null | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(0)
for r in (d.get("Regions") or {}).values():
    for n in (r.get("Nodes") or []):
        ip = n.get("IPv4")
        if ip and ip.count(".") == 3:
            print(ip)
' 2>/dev/null
}

SOCKET=/var/run/tw.haco.networkswitcher.sock

# 先把 status 拿回來 —— 跳板主機要從它推導,而不是讀 relay.conf:
# 那個檔是 600 root-only(裡面有主機位址與金鑰路徑),這支腳本以一般權限跑,
# 讀不到就會靜默退回預設值,然後拿一個假位址去比對 WARP 的排除清單,
# 報出「排除清單缺 0.0.0.0/32」這種看不懂的錯。
if [[ -S "$SOCKET" ]]; then
	STATUS_JSON="$(printf 'status\n' | nc -U "$SOCKET" 2>/dev/null)"
else
	STATUS_JSON=""
fi
RELAY_HOST="$(printf '%s' "$STATUS_JSON" | python3 -c '
import json, sys
try:
    print((json.load(sys.stdin).get("relayTarget") or "").split("@")[-1])
except Exception:
    print("")
' 2>/dev/null)"
WARP_STATUS=""   # 沒裝 warp-cli 時分流那節仍要讀得到,set -u 會抓未定義
# 種子路由。缺任何一條,Tailscale 登入就會在這條線路上被 reset。
REQUIRED_ROUTES=(192.200.0.0/24 199.165.136.0/24)
# WARP 側必須排除的網段。100.64.0.0/10 在預設清單裡,一併確認沒被移除。
#
# 比對是把 warp-cli settings 轉小寫後做字串包含。IPv6 若被後台以未壓縮形式
# 呈現(2606:b740:0049:: 之類),這裡會誤報缺少 —— 後台確定加過卻仍紅字時,
# 先看 `warp-cli settings` 的原始字串再判斷。
#
# **不含 192.200.0.0/24 與 199.165.136.0/24** —— 那兩段要交給 sshuttle 導,
# 在 WARP 排除反而會壞:WARP 的排除是用路由切割實作的(把周圍網段包住、
# 把目標 IP 留在實體介面),那會跟 sshuttle 的 pf 重導打架。實測路由表長這樣:
#
#     192.200.0/26      utun11      ← .0–.63
#     192.200.0.96/30   utun11      ← .96–.99
#     192.200.0.117/32  utun11      ← .101–.116 被刻意跳過,留給實體介面
#
# 那 16 個正是控制平面的 IP。移除這兩條排除之後控制平面才通。
REQUIRED_EXCLUDES=(
	100.64.0.0/10
	fd7a:115c:a1e0::/48
	2606:b740:49::/48
	2606:b740:1::/48
)
REQUIRED_EXCLUDE_HOSTS=(
	controlplane.tailscale.com
	login.tailscale.com
	log.tailscale.com
	api.tailscale.com
)
# 反過來:這兩段**必須不在**排除清單裡,理由就是上面那段註解。
#
# 光靠「沒把它們列進 REQUIRED_EXCLUDES」是不夠的 —— 那只表示這支腳本不要求它們,
# 不表示沒有別人加進去。helper 那邊有硬性防護會丟掉跟跳板路由重疊的網段
# (WARP.desired 的 blocked),但那道防護哪天被改壞了,症狀是「Tailscale 登入被 reset」,
# 沒有人會聯想到排除清單。所以這裡明著驗一次。
FORBIDDEN_EXCLUDES=(192.200.0.0/24 199.165.136.0/24)

echo ""
print_divider "$_CLI_PURPLE" "WARP 分流驗證"
echo ""

# ── 跳板 ────────────────────────────────────────────────────────────────
category "跳板"

if [[ -z "$STATUS_JSON" ]]; then
	item; log_error "助手沒有回應(${_CLI_BLUE}$SOCKET${_CLI_NC})"
	item; log_info "重跑安裝:${_CLI_BLUE}sudo ./install.sh${_CLI_NC}"
fi

if [[ -n "$STATUS_JSON" ]]; then
	read -r RELAY_POLICY RELAY_MODE RELAY_RUNNING RELAY_ROUTES <<<"$(
		printf '%s' "$STATUS_JSON" | python3 -c '
import json, sys
d = json.load(sys.stdin)
print(d.get("relayPolicy", "?"), d.get("relayMode", "?"), d.get("relayRunning", False),
      ",".join(d.get("relayRoutes", [])))
' 2>/dev/null
	)"

	# 政策是使用者要的,模式是當下的結果。all 不管是誰選的都不行 ——
	# 那會把所有 TCP 導進跳板,WARP 等於停用。
	case "$RELAY_POLICY" in
	auto)
		item; log_success "設定 ${_CLI_CYAN}自動${_CLI_NC},目前 ${_CLI_CYAN}${RELAY_MODE}${_CLI_NC}"
		;;
	smart | off)
		item; log_warn "設定 ${_CLI_YELLOW}${RELAY_POLICY}${_CLI_NC}(手動釘死,換網路不會自己調整)"
		;;
	all)
		item; log_error "設定是 ${_CLI_YELLOW}all${_CLI_NC} — 所有 TCP 都走跳板,WARP 形同停用"
		item; log_info "改回自動:${_CLI_BLUE}printf 'relay auto\\n' | nc -U $SOCKET${_CLI_NC}"
		;;
	*)
		item; log_error "讀不到跳板設定"
		;;
	esac

	for route in "${REQUIRED_ROUTES[@]}"; do
		if [[ ",$RELAY_ROUTES," == *",$route,"* ]]; then
			item; log_success "路由含 ${_CLI_BLUE}${route}${_CLI_NC}"
		else
			item; log_error "路由缺 ${_CLI_BLUE}${route}${_CLI_NC}"
		fi
	done

	# DERP 只在跳板真的開著時才需要在路由上。關著代表這個網路沒擋,
	# 那本來就不該有人被導走。
	if [[ "$RELAY_RUNNING" == "True" ]]; then
		DERP_HIT=0
		while read -r ip; do
			[[ -z "$ip" ]] && continue
			[[ ",$RELAY_ROUTES," == *",$ip/32,"* ]] && DERP_HIT=$((DERP_HIT + 1))
		done < <(derp_node_ips)
		if [[ $DERP_HIT -gt 0 ]]; then
			item; log_success "DERP 節點 ${_CLI_BLUE}${DERP_HIT}${_CLI_NC} 個在路由上"
		else
			item; log_error "路由上沒有任何 DERP 節點 — Tailscale 會卡在 no-derp-connection"
		fi
	fi
fi

echo ""

# ── WARP ────────────────────────────────────────────────────────────────
category "WARP"

if ! command -v warp-cli >/dev/null 2>&1; then
	item; log_warn "沒有 warp-cli,跳過 WARP 檢查"
else
	# 以流量實際有沒有走 WARP 為準,不是以 warp-cli 的狀態字串為準。
	# 重連期間會出現 status=Connecting 但 trace 已經 warp=on ——
	# 只看狀態字串的話,報告會自相矛盾:上面說未連線,下面說流量走 WARP。
	WARP_STATUS="$(warp-cli status 2>&1 | head -1 | sed 's/Status update: //')"
	WARP_FLAG="$(curl -s --max-time 6 https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null |
		sed -n 's/^warp=//p')"
	if [[ "$WARP_FLAG" == "on" || "$WARP_FLAG" == "plus" ]]; then
		item; log_success "流量走 WARP ${_CLI_GRAY}(${WARP_STATUS})${_CLI_NC}"
	else
		item; log_warn "沒走 WARP ${_CLI_GRAY}(${WARP_STATUS})${_CLI_NC} — 排除清單仍可檢查"
	fi

	SETTINGS="$(warp-cli settings 2>/dev/null | tr '[:upper:]' '[:lower:]')"
	# 跳板主機的排除是必要的(否則 SSH 會包在 WARP 裡面),但只有在
	# 真的問得到位址時才檢查 —— 拿預設值去比對只會產生看不懂的紅字。
	if [[ -n "$RELAY_HOST" ]]; then REQUIRED_EXCLUDES+=("$RELAY_HOST/32"); fi

	if [[ -z "$SETTINGS" ]]; then
		item; log_error "讀不到 warp-cli settings"
	else
		MISSING=()
		for net in "${REQUIRED_EXCLUDES[@]}"; do
			[[ "$SETTINGS" == *"$net"* ]] || MISSING+=("$net")
		done
		for host in "${REQUIRED_EXCLUDE_HOSTS[@]}"; do
			[[ "$SETTINGS" == *"$host"* ]] || MISSING+=("$host")
		done

		if [[ ${#MISSING[@]} -eq 0 ]]; then
			item; log_success "排除清單完整(${#REQUIRED_EXCLUDES[@]} 網段 + ${#REQUIRED_EXCLUDE_HOSTS[@]} 網域)"
		else
			for entry in "${MISSING[@]}"; do
				item; log_error "排除清單缺 ${_CLI_BLUE}${entry}${_CLI_NC}"
			done
			item; log_info "Zero Trust → Settings → WARP Client → Device settings → Split Tunnels"
			# Team 帳號的話本機 warp-cli 改不動(Invalid account type),只能後台設;
			# 消費者版直接 warp-cli tunnel ip add-range / tunnel host add 就好。
		fi

		# 逗號包起來再比,跟跳板那節同一招 —— 純子字串會讓 192.200.0.0/24
		# 命中 192.0.0.0/24 之類的鄰居(預設清單裡真的有 192.0.0.0/24)。
		EXCLUDED_IPS=",$(warp-cli tunnel ip list 2>/dev/null |
			awk 'NR>1 {print tolower($1)}' | paste -sd, -),"
		for net in "${FORBIDDEN_EXCLUDES[@]}"; do
			if [[ "$EXCLUDED_IPS" == *",${net},"* ]]; then
				item; log_error "排除清單含 ${_CLI_BLUE}${net}${_CLI_NC} — 那段要交給 sshuttle 導"
				item; log_info "WARP 的排除是路由切割,會蓋掉 sshuttle 的 pf 重導,控制平面會斷"
			else
				item; log_success "排除清單不含 ${_CLI_BLUE}${net}${_CLI_NC} ${_CLI_GRAY}(交給 sshuttle)${_CLI_NC}"
			fi
		done

		# 只認 Fallback domains 那一段。整份比對的話,把 ts.net 誤加到
		# Split Tunnels 的網域排除清單也會過關 —— 那是完全不同的設定。
		FALLBACK_BLOCK="$(printf '%s\n' "$SETTINGS" |
			awk '/fallback domains:/ {f=1; next} f && /^[^[:space:]]/ {f=0} f')"
		if [[ "$FALLBACK_BLOCK" == *"ts.net"* ]]; then
			item; log_success "Local Domain Fallback 含 ${_CLI_BLUE}ts.net${_CLI_NC}"
		else
			# 這裡只登記網域,不是指定伺服器 —— 消費者版的 Local Domain Fallback
			# 就只收網域,意思是「這個網域不要問 WARP,落回系統解析器」。
			# 寫成 `ts.net → 100.100.100.100` 會讓人以為要在 WARP 填一台伺服器,
			# 然後跑去 /etc/resolver 手寫一份,跟 Tailscale 自己的管理打架。
			item; log_error "Local Domain Fallback 缺 ${_CLI_BLUE}ts.net${_CLI_NC}(只登記網域,解析交回系統,由 Tailscale 的 100.100.100.100 回答)"
		fi
	fi
fi

echo ""

# ── WireGuard ───────────────────────────────────────────────────────────
category "WireGuard"

# 端點從 scutil 拿,跟 helper 同一個來源(VPNEndpoints.swift)。這裡驗的是
# 「helper 把它們排除了沒」與「隧道在 WARP 下還活著」,不是另一份手工清單。
WG_NAMES="$(scutil --nc list 2>/dev/null | grep ' VPN (' | grep -v 'io.tailscale' | sed -n 's/.*"\(.*\)".*/\1/p')"
if [[ -z "$WG_NAMES" ]]; then
	item; log_info "沒有 VPN 設定,跳過"
elif ! command -v warp-cli >/dev/null 2>&1; then
	item; log_warn "沒有 warp-cli,跳過 WireGuard 排除檢查"
else
	# 逗號包起來再比,跟上面跳板那節同一招 —— 純子字串會讓 1.2.3.4/32 命中 21.2.3.4/32。
	IP_LIST=",$(warp-cli tunnel ip list 2>/dev/null | awk 'NR>1 {print tolower($1)}' | paste -sd, -),"
	while IFS= read -r name; do
		[[ -z "$name" ]] && continue
		REMOTE="$(scutil --nc show "$name" 2>/dev/null | sed -n 's/^ *RemoteAddress : //p')"
		if [[ -z "$REMOTE" || "$REMOTE" == "Multiple endpoints" ]]; then
			item; log_info "${name}:端點 ${REMOTE:-讀不到},略過"
			continue
		fi
		# 跟 VPNEndpoints.stripPort 同一套規則:純 IPv6 冒號很多,不能拿最後一個冒號切。
		if [[ "$REMOTE" == \[*\]* ]]; then
			HOST="${REMOTE#[}"; HOST="${HOST%%]*}"
		elif [[ "$REMOTE" == *:* && "${REMOTE//[^:]/}" == ":" ]]; then
			HOST="${REMOTE%:*}"
		else
			HOST="$REMOTE"
		fi
		# 主機名就解析;解不到的話 helper 那邊也會跳過,這裡同樣不判錯。
		if [[ "$HOST" =~ ^[0-9.]+$ || "$HOST" == *:* ]]; then IPS="$HOST"
		else IPS="$(dscacheutil -q host -a name "$HOST" 2>/dev/null | sed -n 's/^ip_address: //p; s/^ipv6_address: //p')"; fi
		if [[ -z "$IPS" ]]; then
			item; log_info "${name}:端點 ${HOST} 解析不到,略過(helper 那邊也會跳過)"
			continue
		fi
		for ip in $IPS; do
			if [[ "$IP_LIST" == *",${ip}/32,"* || "$IP_LIST" == *",${ip}/128,"* ]]; then
				item; log_success "${name}:端點 ${_CLI_BLUE}${ip}${_CLI_NC} 已排除"
			else
				item; log_error "${name}:端點 ${_CLI_BLUE}${ip}${_CLI_NC} 不在 WARP 排除清單"
				item; log_info "helper 每分鐘會自動補;沒補上就看 /var/log/networkswitcher-helper.log"
			fi
		done
		STATE="$(scutil --nc status "$name" 2>/dev/null | head -1)"
		[[ "$STATE" == "Connected" ]] || continue
		# 目標從 scutil --nc status 的 AdditionalRoutes 拿 —— 那就是這條設定的 AllowedIPs,
		# 不必碰鑰匙圈。第一筆(GatewayAddress 等於自己)是隧道本身的位址,跳過。
		# 對端主機不一定都開著,所以最多試三個,任一個回應就算通。
		TARGETS="$(scutil --nc status "$name" 2>/dev/null | awk '
			/^ *[0-9]+ : <dictionary>/ {d=""; g=""}
			/DestinationAddress :/ {d=$3}
			/GatewayAddress :/ {g=$3}
			/SubnetMask : 255.255.255.255/ { if (d != "" && d != g) print d; d=""; g="" }
		' | head -3)"
		if [[ -z "$TARGETS" ]]; then
			item; log_info "${name}:已連線,但 AllowedIPs 裡沒有 /32 主機可測"
			continue
		fi
		REACHED=""
		for t in $TARGETS; do
			if ping -c 1 -W 1500 "$t" >/dev/null 2>&1; then REACHED="$t"; break; fi
		done
		if [[ -n "$REACHED" ]]; then
			item; log_success "${name}:隧道內 ${_CLI_BLUE}${REACHED}${_CLI_NC} 有回應"
		else
			item; log_error "${name}:隧道內主機都沒回應(試了:$(echo $TARGETS | tr '\n' ' '))— WARP 開著時通常是端點沒排除"
		fi
	done <<<"$WG_NAMES"
fi

echo ""

# ── Tailscale ───────────────────────────────────────────────────────────
category "WireGuard(helper 管理)"

# 官方 App 一次只能跑一條(第二條是黑洞),要同時開好幾條得交給 helper。
# 這裡只驗「該開的有開、而且最近握過手」—— 介面在不代表通,WireGuard 沒有連線狀態,
# 只有最後一次握手;超過三分鐘沒握手,對端多半已經收不到我們。
if [[ -S "$SOCKET" ]]; then
	WG_LINES="$(printf 'wg-list\n' | nc -U "$SOCKET" 2>/dev/null | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    print("ERR"); sys.exit(0)
for t in d.get("tunnels", []):
    if not t.get("enabled"):
        continue
    print("\t".join([t.get("name", t["slug"]), t.get("interface") or "-",
                     str(t.get("handshakeAge", -1)), " ".join(t.get("routes", []))]))
' 2>/dev/null)"
	if [[ "$WG_LINES" == "ERR" ]]; then
		item; log_error "助手的 wg-list 沒有回應"
	elif [[ -z "$WG_LINES" ]]; then
		item; log_info "沒有開著的隧道"
	else
		while IFS=$'\t' read -r name iface age routes; do
			if [[ "$iface" == "-" ]]; then
				item; log_error "${name}:該開著卻沒有介面"
			elif [[ "$age" -ge 0 && "$age" -lt 180 ]]; then
				item; log_success "${name} ${_CLI_GRAY}(${iface},握手 ${age} 秒前)${_CLI_NC}"
			else
				item; log_warn "${name} ${_CLI_GRAY}(${iface})${_CLI_NC} 三分鐘內沒有握手 — 沒流量時正常,有流量就是對端收不到"
			fi
		done <<<"$WG_LINES"
	fi
else
	item; log_warn "助手沒在跑,跳過"
fi

echo ""

category "Tailscale"

if ! command -v tailscale >/dev/null 2>&1 && [[ ! -x /usr/local/bin/tailscale ]]; then
	item; log_warn "沒有 tailscale,跳過"
else
	TS="$(command -v tailscale || echo /usr/local/bin/tailscale)"
	read -r TS_STATE TS_SUFFIX TS_SELF <<<"$(
		"$TS" status --json 2>/dev/null | python3 -c '
import json, sys
d = json.load(sys.stdin)
print(d.get("BackendState", "?"), d.get("MagicDNSSuffix") or "-", (d.get("Self") or {}).get("DNSName") or "-")
' 2>/dev/null
	)"

	if [[ "$TS_STATE" == "Running" ]]; then
		item; log_success "Running ${_CLI_GRAY}(${TS_SUFFIX})${_CLI_NC}"
	else
		item; log_error "狀態 ${_CLI_YELLOW}${TS_STATE:-讀不到}${_CLI_NC} — 控制平面可能沒通過跳板"
	fi

	if [[ "$TS_SELF" != "-" && -n "$TS_SELF" ]]; then
		MAGIC_IP="$(dig +short +time=4 +tries=1 "${TS_SELF%.}" A 2>/dev/null | head -1)"
		if [[ "$MAGIC_IP" == 100.* ]]; then
			item; log_success "MagicDNS ${_CLI_GRAY}${TS_SELF%.}${_CLI_NC} → ${_CLI_BLUE}${MAGIC_IP}${_CLI_NC}"
		else
			item; log_error "MagicDNS 解不到 ${_CLI_GRAY}${TS_SELF%.}${_CLI_NC}"
		fi
	fi

	# ts.net 應該由 Tailscale 自己接管,本機不該有 /etc/resolver/ts.net。
	#
	# 先整份取回再比對,不要 `scutil --dns | grep -q`:grep -q 命中就結束,
	# scutil 收到 SIGPIPE,pipefail 於是把整條管線判成失敗(141)——
	# 明明找得到卻回報「沒有」。
	SCUTIL_DNS="$(scutil --dns 2>/dev/null)"
	if [[ "$SCUTIL_DNS" == *100.100.100.100* ]]; then
		item; log_success "ts.net 由 ${_CLI_BLUE}100.100.100.100${_CLI_NC} 負責"
	else
		item; log_error "系統解析器裡沒有 100.100.100.100"
	fi
	if [[ -e /etc/resolver/ts.net ]]; then
		item; log_warn "有手寫的 ${_CLI_BLUE}/etc/resolver/ts.net${_CLI_NC} — 會跟 Tailscale 自己的管理打架"
	fi

	# Running 不代表資料平面活著:DERP 全斷時 BackendState 照樣是 Running,
	# 只有 Health 會出現「could not connect to the ... relay server」。
	TS_HEALTH="$("$TS" status --json 2>/dev/null | python3 -c '
import json, sys
try:
    h = json.load(sys.stdin).get("Health") or []
except Exception:
    h = ["讀不到"]
print(len(h)); [print(x[:110]) for x in h]
' 2>/dev/null)"
	if [[ "${TS_HEALTH%%$'\n'*}" == "0" ]]; then
		item; log_success "沒有健康警告"
	else
		item; log_error "健康警告:${_CLI_YELLOW}$(printf '%s' "$TS_HEALTH" | sed -n 2p)${_CLI_NC}"
	fi

	# WARP 連著時,DERP 必須在排除清單上 —— tailscaled 綁實體介面連 DERP,
	# 沒排除的會被 WARP 在 socket 層直接拒絕,跳板也接不到(2026-12-15 實測)。
	if [[ "$WARP_STATUS" == *Connected* ]]; then
		DERP_ALL="$(derp_node_ips | sort -u)"
		if [[ -n "$DERP_ALL" ]]; then
			WARP_EXCL=",$(warp-cli tunnel ip list 2>/dev/null | awk 'NR>1 {print $1}' | sed 's#/32$##' | paste -sd, -),"
			MISSING=0
			while read -r ip; do [[ "$WARP_EXCL" == *",$ip,"* ]] || MISSING=$((MISSING + 1)); done <<<"$DERP_ALL"
			TOTAL="$(printf '%s\n' "$DERP_ALL" | wc -l | tr -d ' ')"
			if [[ "$MISSING" == 0 ]]; then
				item; log_success "DERP ${TOTAL} 個節點都在 WARP 排除清單上"
			else
				item; log_error "DERP 有 ${MISSING}/${TOTAL} 個節點沒排除 — WARP 開著時連不上"
			fi
		fi
	fi
fi

echo ""

# ── 分流 ────────────────────────────────────────────────────────────────
category "分流"

# cdn-cgi/trace 一次給出口 IP 與「這條連線有沒有走 WARP」,
# 比只看 IP 可靠 —— 光憑 IP 不是跳板,推不出它就是走了 WARP。
TRACE="$(curl -s --max-time 10 https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null)"
EGRESS="$(printf '%s\n' "$TRACE" | sed -n 's/^ip=//p')"
WARP_FLAG="$(printf '%s\n' "$TRACE" | sed -n 's/^warp=//p')"

if [[ -z "$EGRESS" ]]; then
	item; log_error "量不到一般流量的出口"
elif [[ "$EGRESS" == "$RELAY_HOST" ]]; then
	item; log_error "一般流量的出口是跳板 ${_CLI_BLUE}${EGRESS}${_CLI_NC} — 全部流量都被導走了"
else
	item; log_success "一般流量出口 ${_CLI_BLUE}${EGRESS}${_CLI_NC} ${_CLI_GRAY}(不是跳板)${_CLI_NC}"
fi

case "$WARP_STATUS" in
*Connected*)
	if [[ "$WARP_FLAG" == "on" || "$WARP_FLAG" == "plus" ]]; then
		item; log_success "一般流量確實走 WARP ${_CLI_GRAY}(warp=${WARP_FLAG})${_CLI_NC}"
	else
		item; log_error "WARP 說已連線,但流量沒走它 ${_CLI_GRAY}(warp=${WARP_FLAG:-讀不到})${_CLI_NC}"
	fi
	;;
*)
	item; log_info "WARP 未連線,一般流量走本地 ISP ${_CLI_GRAY}(warp=${WARP_FLAG:-?})${_CLI_NC}"
	;;
esac

# 這裡原本有一條 curl 控制平面的檢查,拿掉了。它同時有兩個毛病:
#
#   · 不分辨路徑 —— WARP 沒排除控制平面時照樣 200,走的是 WARP 不是跳板。
#   · 會誤報 —— 經 sshuttle 時本機 proxy 立刻握手成功,遠端那一段失敗才斷,
#     curl 看到的是 reset。實測 Tailscale 明明 Running、健康警告 0,
#     這條卻回 000。
#
# 控制平面通不通,Tailscale 自己的 BackendState 與 Health 是更準的答案,
# 上面那節已經在看了。

echo ""
if [[ $FAILURES -eq 0 ]]; then
	log_success "分流符合設計"
else
	log_error "共 ${FAILURES} 項不符,細節見上"
fi
echo ""
print_divider "$_CLI_PURPLE"
echo ""

[[ $FAILURES -eq 0 ]]
