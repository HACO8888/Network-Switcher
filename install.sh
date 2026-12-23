#!/bin/bash
# Network Switcher 安裝 — 需要 sudo。
#
# 裝三個 LaunchDaemon:
#   loopback  建立 127.0.0.2 別名(牆外模式的轉發器要綁它)
#   doh-world 127.0.0.2:53 → 經 dns.example.com 中繼到公開解析器
#   helper    unix socket,代 App 執行 networksetup
set -euo pipefail
cd "$(dirname "$0")"

[ "$(id -u)" = 0 ] || { echo "請用 sudo 執行:sudo ./install.sh"; exit 1; }

REAL_USER="${SUDO_USER:-$(stat -f %Su /dev/console)}"
FWD=/usr/local/libexec/networkswitcher-forwarder
[ -d "build/Network Switcher.app" ] || { echo "還沒編譯。先跑:./build.sh"; exit 1; }

# 部署專屬的值全部來自 config.sh —— 自己的主機位址不進版控。
if [ ! -f config.sh ]; then
	echo "找不到 config.sh。先複製範本再填:"
	echo "    cp config.example.sh config.sh"
	echo "    \$EDITOR config.sh"
	echo
	echo "還沒有跳板主機的話,看 docs/relay-host-setup.md(有一鍵腳本)。"
	exit 1
fi
# shellcheck disable=SC1091
. ./config.sh

for required in RELAY_HOST DOH_URL DOH_HOST DOH_IP; do
	eval "value=\${$required:-}"
	[ -n "$value" ] || { echo "config.sh 裡的 $required 是空的"; exit 1; }
done

# 校網會 reset 直連 cloudflare-dns.com / dns.google 的 TLS(SNI 過濾),
# 所以「牆外的世界」走自己的伺服器中繼 — 伺服器在牆外,替我們去問公開解析器。
DOH_WORLD="$DOH_URL"

# ── 從舊名稱升級 ────────────────────────────────────────────────────────
#
# 這個專案原本叫 DNS Switcher,識別碼是 tw.haco.dnsswitcher.*。
# 不主動卸掉的話,那三支 root daemon 會永遠留在系統上跑一份沒人維護的舊程式,
# 而且它跟新版會搶同一個 unix socket 與 pf anchor。
echo "→ 清掉舊名稱(DNS Switcher)的殘留"
for old in helper doh-haco doh-world loopback; do
	oldplist="/Library/LaunchDaemons/tw.haco.dnsswitcher.$old.plist"
	[ -f "$oldplist" ] || continue
	launchctl bootout system "$oldplist" 2>/dev/null || true
	rm -f "$oldplist"
	echo "  ✓ 卸掉 tw.haco.dnsswitcher.$old"
done
if [ -f /Library/LaunchAgents/tw.haco.dnsswitcher.app.plist ]; then
	launchctl bootout "gui/$(id -u "$REAL_USER")/tw.haco.dnsswitcher.app" 2>/dev/null || true
	rm -f /Library/LaunchAgents/tw.haco.dnsswitcher.app.plist
fi
# 狀態要搬過去,不然學到的路由、記住的網路清單、跳板模式全部歸零。
if [ -d "/Library/Application Support/DNS Switcher" ] &&
	[ ! -d "/Library/Application Support/Network Switcher" ]; then
	mv "/Library/Application Support/DNS Switcher" "/Library/Application Support/Network Switcher"
	echo "  ✓ 搬移狀態目錄(路由表與網路清單保留)"
fi
rm -f /usr/local/libexec/dnsswitcher-helper /usr/local/libexec/dnsswitcher-forwarder \
	/var/run/tw.haco.dnsswitcher.sock /var/run/dnsswitcher-sshuttle.pid
rm -rf "/Applications/DNS Switcher.app"

echo "→ 釘住上游 IP(避免轉發器要靠自己解析自己)"
DOH_IP="$DOH_IP" DOH_HOST="$DOH_HOST" python3 - <<'PYEOF'
import ipaddress, os, pathlib
# 內容要跟 helper 的 Upstream.pinned 一字不差,不然每裝一次兩邊就互相改寫一次。
BEGIN, END = "# >>> network-switcher >>>", "# <<< network-switcher <<<"
block = f"""{BEGIN}
# 轉發器啟動時系統 DNS 已指向它自己,解析上游主機名會死鎖。
# 這一行把上游 IP 釘死,打斷這個循環。
{os.environ['DOH_IP']}  {os.environ['DOH_HOST']}
{END}"""
p = pathlib.Path("/etc/hosts")
text = p.read_text()

# 舊名稱的區塊要一併清掉,否則 /etc/hosts 會同時釘著兩筆,
# 而其中一筆指向你可能已經換掉的舊伺服器 —— 那種錯最難查。
OLD_BEGIN, OLD_END = "# >>> dns-switcher >>>", "# <<< dns-switcher <<<"
if OLD_BEGIN in text:
    head, rest = text.split(OLD_BEGIN, 1)
    tail = rest.split(OLD_END, 1)[1] if OLD_END in rest else ""
    text = head.rstrip("\n") + "\n" + tail.lstrip("\n")
    print("  已移除舊名稱的釘選區塊")

try:
    ipaddress.ip_address(os.environ["DOH_HOST"])
    block = ""      # 端點直接寫 IP,沒有名稱要解析,不必釘
except ValueError:
    pass

if BEGIN in text:
    head, rest = text.split(BEGIN, 1)
    # 結尾標記不見了就只拿掉開頭那一行 —— 後面可能是使用者自己的內容,不能整段刪。
    tail = rest.split(END, 1)[1] if END in rest else "\n" + rest.split("\n", 1)[-1]
    text = head.rstrip("\n") + ("\n\n" + block if block else "") + tail
elif block:
    text = text.rstrip("\n") + "\n\n" + block + "\n"
p.write_text(text)
print("  /etc/hosts 已更新")
PYEOF

echo "→ 安裝特權元件"
mkdir -p /usr/local/libexec
install -m 755 -o root -g wheel build/networkswitcher-helper /usr/local/libexec/networkswitcher-helper
install -m 755 -o root -g wheel build/networkswitcher-forwarder "$FWD"

daemon() { # $1=標籤  $2...=程式與參數
	local label="$1"; shift
	local plist="/Library/LaunchDaemons/$label.plist"
	# 這些服務壞掉時原本什麼痕跡都不留,查一次問題要重建整條證據鏈。
	# 標準輸出一律落到 /var/log,下次直接看 log 就知道斷在哪。
	#
	# 用 -stdout 後綴跟 helper 自己寫的 networkswitcher-helper.log 分開:
	# 那支有自己的輪替邏輯,兩個寫入者共用同一個檔會在改名時把訊息寫進舊 fd。
	local log="/var/log/networkswitcher-${label##*.}-stdout.log"
	{
		echo '<?xml version="1.0" encoding="UTF-8"?>'
		echo '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">'
		echo '<plist version="1.0"><dict>'
		echo "	<key>Label</key><string>$label</string>"
		echo '	<key>ProgramArguments</key><array>'
		for arg in "$@"; do echo "		<string>$arg</string>"; done
		echo '	</array>'
		echo '	<key>RunAtLoad</key><true/>'
		echo '	<key>KeepAlive</key><true/>'
		echo '	<key>ThrottleInterval</key><integer>5</integer>'
		# 沒寫的話 macOS 會把它當背景工作限速(優先權 20,一般 App 是 47)。這幾支是使用者
		# 正在等的:DNS 查詢、選單按下去的動作,還有助手開出來的 sshuttle —— 子行程會繼承限速,
		# 電腦一忙,經跳板的流量就跟著慢。
		echo '	<key>ProcessType</key><string>Interactive</string>'
		echo "	<key>StandardOutPath</key><string>$log</string>"
		echo "	<key>StandardErrorPath</key><string>$log</string>"
		echo '</dict></plist>'
	} > "$plist"
	chown root:wheel "$plist"
	chmod 644 "$plist"
	launchctl bootout system "$plist" 2>/dev/null || true
	# bootout 是非同步的,舊行程還沒收完就 bootstrap 會回 `5: Input/output error`。
	# 在 set -e 底下那等於裝到一半退出 —— 舊的卸了、新的沒上,DNS 轉發器與 helper 都不在。
	local try
	for try in 1 2 3 4 5 6; do
		if launchctl bootstrap system "$plist" 2>/dev/null; then
			echo "  ✓ $label"
			return 0
		fi
		sleep 1
	done
	echo "  ✗ $label 註冊失敗:launchctl bootstrap system $plist"
	return 1
}

# 要在註冊 helper 之前寫好:helper 一起來就會讀,晚寫的話第一次安裝會看到「還沒設定跳板主機」。
echo "→ 設定跳板"
STATE="/Library/Application Support/Network Switcher"
mkdir -p "$STATE"
KEY="${RELAY_KEY:-$(eval echo ~"$REAL_USER")/.ssh/id_ed25519}"
cat > "$STATE/relay.conf" <<EOF
# sshuttle 連過去的跳板主機。helper 以 root 執行,所以這把金鑰要 root 讀得到。
# 這個檔由 install.sh 依 config.sh 產生,手改會在下次安裝時被蓋掉。
host=$RELAY_HOST
key=$KEY
EOF
chmod 600 "$STATE/relay.conf"

# helper 自己也讀一份完整設定(跳板 + DoH + 釘選用的 IP)。
# 目標是讓 helper 能維護 /etc/hosts 與 relay.conf,install.sh 從必要條件
# 退成「第一次的種子」—— 之後從 App 改設定就不必再開終端機。
cat > "$STATE/upstream.conf" <<EOF
# 由 install.sh 依 config.sh 產生。之後從 App 改設定會整份覆蓋。
relayHost=$RELAY_HOST
relayKey=$KEY
dohURL=$DOH_URL
dohHost=$DOH_HOST
dohIP=$DOH_IP
EOF
chmod 600 "$STATE/upstream.conf"
if [ -r "$KEY" ]; then echo "  ✓ 金鑰 $KEY"; else echo "  ⚠ 找不到 $KEY,跳板會連不上"; fi

echo "→ 準備工具(複製到只有管理者改得動的地方)"
./protect-tools.sh

echo "→ 註冊背景服務"
# loopback 別名要先於轉發器;轉發器有 KeepAlive,別名還沒好會自動重試。
LOOPBACK_PLIST=/Library/LaunchDaemons/tw.haco.networkswitcher.loopback.plist
cat > "$LOOPBACK_PLIST" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
	<key>Label</key><string>tw.haco.networkswitcher.loopback</string>
	<key>ProgramArguments</key>
	<array>
		<string>/sbin/ifconfig</string><string>lo0</string>
		<string>alias</string><string>127.0.0.2</string><string>up</string>
	</array>
	<key>RunAtLoad</key><true/>
</dict></plist>
EOF
chown root:wheel "$LOOPBACK_PLIST"; chmod 644 "$LOOPBACK_PLIST"
launchctl bootout system "$LOOPBACK_PLIST" 2>/dev/null || true
launchctl bootstrap system "$LOOPBACK_PLIST"
echo "  ✓ tw.haco.networkswitcher.loopback"

# 舊版還有一支綁 127.0.0.1 的 doh-haco。這次移除「挖地道」模式,
# 一併卸掉 —— 留著會是一支沒有任何模式指向它的常駐行程。
launchctl bootout system /Library/LaunchDaemons/tw.haco.networkswitcher.doh-haco.plist 2>/dev/null || true
rm -f /Library/LaunchDaemons/tw.haco.networkswitcher.doh-haco.plist

# 備援上游是選填的:主要端點沒有回應時才用。
FWD_ARGS=("$FWD" --listen 127.0.0.2 --upstream "$DOH_WORLD")
[ -n "${DOH_FALLBACK:-}" ] && FWD_ARGS+=(--upstream "$DOH_FALLBACK")
daemon tw.haco.networkswitcher.doh-world "${FWD_ARGS[@]}"

daemon tw.haco.networkswitcher.helper /usr/local/libexec/networkswitcher-helper

echo "→ 安裝 App"
rm -rf "/Applications/Network Switcher.app"
cp -R "build/Network Switcher.app" /Applications/
chown -R "$REAL_USER" "/Applications/Network Switcher.app"

echo "→ 設定登入時自動啟動"
AGENT=/Library/LaunchAgents/tw.haco.networkswitcher.app.plist
cat > "$AGENT" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
	<key>Label</key><string>tw.haco.networkswitcher.app</string>
	<key>ProgramArguments</key>
	<array><string>/Applications/Network Switcher.app/Contents/MacOS/Network Switcher</string></array>
	<key>RunAtLoad</key><true/>
	<!-- 沒寫的話 macOS 會把它當背景工作限速。電腦一忙,點了圖示要等好幾秒面板才出來。 -->
	<key>ProcessType</key><string>Interactive</string>
	<!-- 不設 KeepAlive — 選單裡的「結束」要真的能結束。 -->
</dict></plist>
EOF
chown root:wheel "$AGENT"; chmod 644 "$AGENT"
UID_OF_USER="$(id -u "$REAL_USER")"
# 使用者自己點開的那個不歸 launchd 管,bootout 收不到,不關的話選單列上會有兩個圖示。
pkill -f "^/Applications/Network Switcher.app/Contents/MacOS/" 2>/dev/null || true
launchctl bootout "gui/$UID_OF_USER/tw.haco.networkswitcher.app" 2>/dev/null || true
launchctl bootstrap "gui/$UID_OF_USER" "$AGENT" 2>/dev/null || true
echo "  ✓ tw.haco.networkswitcher.app"

sleep 3
echo
echo "=========== 驗證 ==========="
for d in loopback doh-world helper; do
	printf "  %-10s " "$d"
	launchctl print "system/tw.haco.networkswitcher.$d" >/dev/null 2>&1 && echo "已載入" || echo "未載入"
done
printf "  %-10s " "127.0.0.2"
ifconfig lo0 | grep -q 127.0.0.2 && echo "別名已建立" || echo "別名缺失"
echo
echo "  轉發器回應測試"
# 剛起來的轉發器第一次查詢要先跟上游建 TLS 連線,實測會超過兩秒。
# 逾時抓太短會把還在暖機的轉發器誤判成掛掉。
printf "    牆外的世界 127.0.0.2  "
dig +short +time=8 +tries=1 @127.0.0.2 example.com 2>/dev/null | head -1 || true
echo
echo "  跳板"
printf "    模式: "; cat "$STATE/relay-mode.txt" 2>/dev/null || echo "off(尚未設定)"
echo
echo "  選單列圖示變成驚嘆號、或行為不如預期時,先看這裡:"
echo "    tail -f /var/log/networkswitcher-helper.log"
echo
echo "完成。到 /Applications 開啟「Network Switcher」,圖示會出現在選單列右側。"
