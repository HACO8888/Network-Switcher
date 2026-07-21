#!/bin/bash
# 移除 DNS Switcher 的所有系統變更。
set -uo pipefail
[ "$(id -u)" = 0 ] || { echo "請用 sudo 執行:sudo ./uninstall.sh"; exit 1; }

echo "→ 把 DNS 交還 DHCP"
service="$(/usr/sbin/networksetup -listnetworkserviceorder \
	| awk -v dev="$(route -n get default 2>/dev/null | awk '/interface:/{print $2}')" \
	  '/^\(/{name=substr($0, index($0,")")+2)} $0 ~ "Device: " dev ")" {print name; exit}')"
[ -n "${service:-}" ] && /usr/sbin/networksetup -setdnsservers "$service" Empty

echo "→ 停用登入自動啟動"
launchctl bootout "gui/$(id -u "${SUDO_USER:-$(stat -f %Su /dev/console)}")/tw.haco.dnsswitcher.app" 2>/dev/null
rm -f /Library/LaunchAgents/tw.haco.dnsswitcher.app.plist

echo "→ 卸載背景服務"
for d in helper doh-haco doh-world loopback; do
	plist="/Library/LaunchDaemons/tw.haco.dnsswitcher.$d.plist"
	launchctl bootout system "$plist" 2>/dev/null
	rm -f "$plist"
	echo "  ✓ $d"
done

echo "→ 還原 /etc/hosts"
python3 - <<'PYEOF'
import pathlib
BEGIN, END = "# >>> dns-switcher >>>", "# <<< dns-switcher <<<"
p = pathlib.Path("/etc/hosts"); text = p.read_text()
if BEGIN in text:
    head, rest = text.split(BEGIN, 1)
    tail = rest.split(END, 1)[1] if END in rest else ""
    p.write_text(head.rstrip("\n") + "\n" + tail.lstrip("\n"))
    print("  已移除釘選區塊")
else:
    print("  沒有釘選區塊")
PYEOF

echo "→ 移除檔案"
rm -f /usr/local/libexec/dnsswitcher-helper /usr/local/libexec/dnsswitcher-forwarder \
      /var/run/tw.haco.dnsswitcher.sock
rm -rf "/Applications/DNS Switcher.app"
ifconfig lo0 -alias 127.0.0.2 2>/dev/null

dscacheutil -flushcache; killall -HUP mDNSResponder 2>/dev/null
echo "完成。"
