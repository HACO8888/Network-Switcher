#!/bin/bash
# 移除 Network Switcher 的所有系統變更。
set -uo pipefail
[ "$(id -u)" = 0 ] || { echo "請用 sudo 執行:sudo ./uninstall.sh"; exit 1; }

echo "→ 把 DNS 交還 DHCP"
# 掃過每一個服務,不是只處理當下上網那個 —— 設定會留在所有用過的介面上,
# 只清主要服務的話,下次換網路又會冒出一個指向已經被移除的轉發器的 DNS。
# 只動這支程式設過的位址,使用者自己填的 DNS 不碰。
/usr/sbin/networksetup -listallnetworkservices 2>/dev/null | tail -n +2 | while read -r service; do
	service="${service#\*}"
	current="$(/usr/sbin/networksetup -getdnsservers "$service" 2>/dev/null | tr '\n' ' ')"
	case "$current" in
		*127.0.0.1*|*127.0.0.2*)
			/usr/sbin/networksetup -setdnsservers "$service" Empty 2>/dev/null \
				&& echo "  ✓ $service"
			;;
	esac
done

echo "→ 停用登入自動啟動"
for label in tw.haco.networkswitcher.app tw.haco.dnsswitcher.app; do
	launchctl bootout "gui/$(id -u "${SUDO_USER:-$(stat -f %Su /dev/console)}")/$label" 2>/dev/null
	rm -f "/Library/LaunchAgents/$label.plist"
done

echo "→ 卸載背景服務"
# 兩組名稱都要收:這個專案原本叫 DNS Switcher,識別碼是 tw.haco.dnsswitcher.*。
# 只清新的話,舊 daemon 會留在系統上跑一份已經被刪掉的二進位,而且沒有任何提示。
for prefix in tw.haco.networkswitcher tw.haco.dnsswitcher; do
	for d in helper doh-haco doh-world loopback; do
		plist="/Library/LaunchDaemons/$prefix.$d.plist"
		[ -f "$plist" ] || continue
		launchctl bootout system "$plist" 2>/dev/null
		rm -f "$plist"
		echo "  ✓ $prefix.$d"
	done
done

echo "→ 收掉跳板與 WireGuard"
# 它們是獨立行程,helper 卸載後會繼續活著 —— 尤其 sshuttle,pf 規則會繼續重導流量,
# 而且再也沒有人管得到它。要在刪掉 pidfile 與狀態目錄之前做。
PIDFILE=/var/run/networkswitcher-sshuttle.pid
if [ -f "$PIDFILE" ] && ps -p "$(cat "$PIDFILE")" -o command= 2>/dev/null | grep -q sshuttle; then
	kill "$(cat "$PIDFILE")" && echo "  ✓ sshuttle"
fi
for f in /var/run/networkswitcher-wg/*.name; do
	[ -f "$f" ] || continue
	# 刪掉 UAPI socket,wireguard-go 會自己收掉介面結束。
	rm -f "/var/run/wireguard/$(cat "$f").sock" && echo "  ✓ $(basename "$f" .name)"
done
VPNPID=/var/run/networkswitcher-vpn/openconnect.pid
if [ -f "$VPNPID" ] && ps -p "$(cat "$VPNPID")" -o command= 2>/dev/null | grep -q openconnect; then
	kill "$(cat "$VPNPID")" && sleep 3 && echo "  ✓ 校園 VPN"
fi
rm -rf /var/run/networkswitcher-vpn
pkill -f "ControlPath=/var/run/networkswitcher-ssh/" 2>/dev/null; rm -rf /var/run/networkswitcher-ssh
grep -ls '^# networkswitcher wg ' /etc/resolver/* 2>/dev/null | while read -r f; do rm -f "$f"; done
rm -rf /var/run/networkswitcher-wg

echo "→ 還原 /etc/hosts"
python3 - <<'PYEOF'
import pathlib
MARKERS = [("# >>> network-switcher >>>", "# <<< network-switcher <<<"),
           ("# >>> dns-switcher >>>", "# <<< dns-switcher <<<")]
p = pathlib.Path("/etc/hosts"); text = p.read_text()
removed = 0
# 兩組標記都要掃 —— 從舊版升級上來的機器 /etc/hosts 裡可能兩個都有。
for BEGIN, END in MARKERS:
    while BEGIN in text:
        head, rest = text.split(BEGIN, 1)
        # 結尾標記不見了就只拿掉開頭那一行 —— 後面可能是使用者自己的內容。
        tail = rest.split(END, 1)[1] if END in rest else rest.split("\n", 1)[-1]
        text = head.rstrip("\n") + "\n" + tail.lstrip("\n")
        removed += 1
if removed:
    p.write_text(text)
    print(f"  已移除 {removed} 個釘選區塊")
else:
    print("  沒有釘選區塊")
PYEOF

echo "→ 移除檔案"
rm -f /usr/local/libexec/networkswitcher-helper /usr/local/libexec/networkswitcher-forwarder \
      /usr/local/libexec/dnsswitcher-helper /usr/local/libexec/dnsswitcher-forwarder \
      /var/run/tw.haco.networkswitcher.sock /var/run/tw.haco.dnsswitcher.sock \
      /var/run/networkswitcher-sshuttle.pid /var/run/networkswitcher-sshuttle.origin /var/run/dnsswitcher-sshuttle.pid
rm -f /var/log/networkswitcher-*.log /var/log/networkswitcher-*.log.1 \
      /var/log/dnsswitcher-*.log /var/log/dnsswitcher-*.log.1
rm -rf /usr/local/libexec/networkswitcher-tools
rm -rf "/Applications/Network Switcher.app" "/Applications/DNS Switcher.app"
ifconfig lo0 -alias 127.0.0.2 2>/dev/null

# 記住的模式與跳板設定。留著會讓重裝後莫名其妙回到上次的狀態。
rm -rf "/Library/Application Support/Network Switcher" "/Library/Application Support/DNS Switcher"

dscacheutil -flushcache; killall -HUP mDNSResponder 2>/dev/null
echo "完成。"
