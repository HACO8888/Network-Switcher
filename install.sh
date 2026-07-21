#!/bin/bash
# DNS Switcher 安裝 — 需要 sudo。
#
# 裝三個 LaunchDaemon:
#   loopback  建立 127.0.0.2 別名(牆外模式的轉發器要綁它)
#   doh-haco  127.0.0.1:53 → https://dns.example.com/dns-query
#   doh-world 127.0.0.2:53 → Cloudflare + Google DoH
#   helper    unix socket,代 App 執行 networksetup
set -euo pipefail
cd "$(dirname "$0")"

[ "$(id -u)" = 0 ] || { echo "請用 sudo 執行:sudo ./install.sh"; exit 1; }

REAL_USER="${SUDO_USER:-$(stat -f %Su /dev/console)}"
CFD="$(command -v cloudflared || echo /opt/homebrew/bin/cloudflared)"
[ -x "$CFD" ] || { echo "找不到 cloudflared。先跑:brew install cloudflared"; exit 1; }
[ -d "build/DNS Switcher.app" ] || { echo "還沒編譯。先跑:./build.sh"; exit 1; }

DOH_HACO="https://dns.example.com/dns-query"

echo "→ 釘住上游 IP(避免轉發器要靠自己解析自己)"
python3 - <<'PYEOF'
import pathlib
BEGIN, END = "# >>> dns-switcher >>>", "# <<< dns-switcher <<<"
block = f"""{BEGIN}
# 轉發器啟動時系統 DNS 已指向它自己,解析上游主機名會死鎖。
# 這幾行把上游 IP 釘死,打斷這個循環。伺服器換 IP 時要一起改。
203.0.113.10  dns.example.com
1.1.1.1        cloudflare-dns.com
8.8.8.8        dns.google
{END}"""
p = pathlib.Path("/etc/hosts")
text = p.read_text()
if BEGIN in text:
    head, rest = text.split(BEGIN, 1)
    tail = rest.split(END, 1)[1] if END in rest else ""
    text = head.rstrip("\n") + "\n" + block + tail
else:
    text = text.rstrip("\n") + "\n\n" + block + "\n"
p.write_text(text)
print("  /etc/hosts 已更新")
PYEOF

echo "→ 安裝特權助手"
install -m 755 -o root -g wheel build/dnsswitcher-helper /usr/local/libexec/dnsswitcher-helper

daemon() { # $1=標籤  $2...=程式與參數
	local label="$1"; shift
	local plist="/Library/LaunchDaemons/$label.plist"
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
		echo '</dict></plist>'
	} > "$plist"
	chown root:wheel "$plist"
	chmod 644 "$plist"
	launchctl bootout system "$plist" 2>/dev/null || true
	launchctl bootstrap system "$plist"
	echo "  ✓ $label"
}

echo "→ 註冊背景服務"
# loopback 別名要先於轉發器;轉發器有 KeepAlive,別名還沒好會自動重試。
LOOPBACK_PLIST=/Library/LaunchDaemons/tw.haco.dnsswitcher.loopback.plist
cat > "$LOOPBACK_PLIST" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
	<key>Label</key><string>tw.haco.dnsswitcher.loopback</string>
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
echo "  ✓ tw.haco.dnsswitcher.loopback"

daemon tw.haco.dnsswitcher.doh-haco \
	"$CFD" proxy-dns --address 127.0.0.1 --port 53 --upstream "$DOH_HACO"

daemon tw.haco.dnsswitcher.doh-world \
	"$CFD" proxy-dns --address 127.0.0.2 --port 53 \
	--upstream https://cloudflare-dns.com/dns-query \
	--upstream https://dns.google/dns-query

daemon tw.haco.dnsswitcher.helper /usr/local/libexec/dnsswitcher-helper

echo "→ 安裝 App"
rm -rf "/Applications/DNS Switcher.app"
cp -R "build/DNS Switcher.app" /Applications/
chown -R "$REAL_USER" "/Applications/DNS Switcher.app"

sleep 3
echo
echo "=========== 驗證 ==========="
for d in loopback doh-haco doh-world helper; do
	printf "  %-10s " "$d"
	launchctl print "system/tw.haco.dnsswitcher.$d" >/dev/null 2>&1 && echo "已載入" || echo "未載入"
done
printf "  %-10s " "127.0.0.2"
ifconfig lo0 | grep -q 127.0.0.2 && echo "別名已建立" || echo "別名缺失"
echo
echo "  轉發器回應測試"
printf "    挖地道     127.0.0.1  "
dig +short +time=3 +tries=1 @127.0.0.1 example.com 2>/dev/null | head -1 || true
printf "    牆外的世界 127.0.0.2  "
dig +short +time=3 +tries=1 @127.0.0.2 example.com 2>/dev/null | head -1 || true
echo
echo "完成。到 /Applications 開啟「DNS Switcher」,圖示會出現在選單列右側。"
