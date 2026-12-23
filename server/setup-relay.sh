#!/bin/sh
# 在跳板主機上跑這支 —— 把一台能 SSH 進去的主機準備成 sshuttle 的跳板。
#
# 平常不必自己跑,`./quick-install.sh` 會代勞。要單獨跑的話:
#
#   ssh root@你的主機 sh -s -- "$(cat ~/.ssh/id_ed25519.pub)" < server/setup-relay.sh
#
# 加 --keep-password 就只放金鑰、不關密碼登入。
#
# sshuttle 的需求其實只有兩個:能 SSH 進去、遠端有 python3。
# 這支腳本負責的是「確認這兩件事成立」,以及把 SSH 收緊到只剩金鑰登入。
#
# **只能用 POSIX sh 的寫法。** Alpine、OpenWrt、FreeBSD 預設都沒有 bash。
# 支援哪些系統、怎麼驗證的,見 docs/relay-host-setup.md 與 scripts/test-relay-hosts.sh。
set -u

ESC="$(printf '\033')"
log_info()    { echo "${ESC}[0;36m[i]${ESC}[0m $*"; }
log_success() { echo "${ESC}[0;32m[✓]${ESC}[0m $*"; }
log_warn()    { echo "${ESC}[0;33m[!]${ESC}[0m $*"; }
log_error()   { echo "${ESC}[0;31m[✗]${ESC}[0m $*"; }
have()        { command -v "$1" >/dev/null 2>&1; }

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

# 非互動的 SSH 給的 PATH 常常沒有 sbin,sshd 與某些套件管理員就在那裡。
PATH="$PATH:/usr/local/sbin:/usr/sbin:/sbin:/usr/local/bin:/usr/pkg/bin"
export PATH

OS_NAME="$(. /etc/os-release 2>/dev/null && echo "${PRETTY_NAME:-}")"
[ -n "$OS_NAME" ] || OS_NAME="$(uname -sr)"
echo ""
log_info "跳板主機:$OS_NAME"

# 不是 root 也行(雲端主機常常是 ubuntu、ec2-user 這種帳號),需要權限的步驟才用 sudo。
# 一定要 -n:這裡沒有終端機可以輸入密碼,等下去只會卡死。
SUDO=""
PRIVILEGED=1
if [ "$(id -u)" != 0 ]; then
	if have sudo && sudo -n true 2>/dev/null; then SUDO="sudo -n"
	elif have doas && doas -n true 2>/dev/null; then SUDO="doas -n"
	else PRIVILEGED=0
	fi
fi

# ── python3 ────────────────────────────────────────────────────────────
# sshuttle 會把自己的伺服器端程式碼送過來,用遠端的 python3 執行。
# 沒有它整個跳板就不成立,而錯誤訊息只會是一句含糊的 "broken pipe"。

# 檢查「真的跑得動」而且標準模組齊全,不是只看檔案在不在:
# OpenWrt 的 python3-light 有 python3 這個指令,卻缺一半的模組。
python_ok() { python3 -c 'import sys, socket, select, struct, zlib, subprocess, platform; sys.exit(sys.version_info < (3, 6))' 2>/dev/null; }

install_python() {
	if have apt-get; then
		# 剛開機的雲端主機正在背景更新套件,會佔著鎖;等它,不要直接失敗。
		$SUDO env LC_ALL=C DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=120 update -qq &&
			$SUDO env LC_ALL=C DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=120 install -y -qq python3
	elif have dnf; then $SUDO dnf install -y -q python3
	elif have microdnf; then $SUDO microdnf install -y python3
	elif have tdnf; then $SUDO tdnf install -y -q python3
	elif have yum; then $SUDO yum install -y -q python3
	elif have zypper; then $SUDO zypper --non-interactive --quiet install python3
	elif have pacman; then
		# 不能只 -Sy:只更新清單、不更新系統,Arch 會裝到跟現有函式庫對不起來的版本。
		$SUDO pacman -Syu --noconfirm --needed python
	elif have apk; then $SUDO apk add --quiet python3
	elif have xbps-install; then $SUDO xbps-install -Syu xbps && $SUDO xbps-install -Sy python3
	elif have emerge; then $SUDO emerge --quiet --noreplace dev-lang/python
	elif have eopkg; then $SUDO eopkg install -y python3
	elif have opkg; then $SUDO opkg update && $SUDO opkg install python3
	elif have pkg_add; then $SUDO pkg_add -I python3
	elif have pkgin; then $SUDO pkgin -y install python312
	elif have pkg; then
		$SUDO env ASSUME_ALWAYS_YES=yes pkg install -q python3
	else return 1
	fi
}

if python_ok; then
	log_success "python3 $(python3 -c 'import platform; print(platform.python_version())')"
elif [ -e /etc/NIXOS ]; then
	log_error "NixOS 的套件要寫在設定檔裡,這支腳本不能代勞"
	log_info "在 configuration.nix 加 environment.systemPackages = [ pkgs.python3 ];"
	log_info "跑 nixos-rebuild switch,再重跑這支"
	exit 1
elif [ "$PRIVILEGED" = 0 ]; then
	log_error "沒有 python3,而 $(id -un) 沒有免密碼的 sudo,裝不了"
	log_info "請先登入主機裝好 python3(3.6 以上),再重跑這支"
	exit 1
else
	log_info "沒有可用的 python3,安裝中…"
	install_log="$(install_python 2>&1 </dev/null)" || true
	hash -r 2>/dev/null || true
	if python_ok; then
		log_success "python3 已安裝"
	else
		log_error "python3 裝不起來,請自己裝好(3.6 以上)再重跑這支"
		printf '%s\n' "$install_log" | tail -n 5
		exit 1
	fi
fi

# ── 金鑰 ───────────────────────────────────────────────────────────────

# 不只靠 ssh-keygen:用 dropbear 的主機(OpenWrt、部分 NAS)沒有它。
valid_key() {
	set -f
	# shellcheck disable=SC2086 # 就是要拆成「類型 內容 註解」
	set -- $1
	set +f
	case "${1:-}" in
		ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521|sk-*@openssh.com) ;;
		*) return 1 ;;
	esac
	case "${2:-}" in
		*[!A-Za-z0-9+/=]*) return 1 ;;
		AAAA*) [ "${#2}" -ge 60 ] ;;
		*) return 1 ;;
	esac
}

# OpenWrt 的 dropbear 只看這個檔,放在 ~/.ssh 沒有用。
if [ -d /etc/dropbear ] && ! have sshd && [ "$(id -u)" = 0 ]; then
	KEYS=/etc/dropbear/authorized_keys
else
	KEYS="$HOME/.ssh/authorized_keys"
fi

if [ -z "$PUBKEY" ]; then
	log_warn "沒有帶公鑰參數,跳過"
elif ! valid_key "$PUBKEY"; then
	log_error "這不是一把有效的公鑰,什麼都沒改:$(printf '%.40s' "$PUBKEY")"
	exit 1
elif [ -e /etc/NIXOS ] && [ "$(id -u)" = 0 ] && [ ! -w "$HOME" ]; then
	log_error "NixOS 的金鑰要寫在 users.users.root.openssh.authorizedKeys.keys"
	exit 1
else
	mkdir -p "$(dirname "$KEYS")" && touch "$KEYS" || { log_error "寫不進 $KEYS"; exit 1; }
	case "$KEYS" in "$HOME"/*) chmod 700 "$HOME/.ssh" ;; esac
	chmod 600 "$KEYS"
	if grep -qF "$PUBKEY" "$KEYS"; then
		log_success "這把金鑰已經在主機上"
	else
		# 最後一行沒有換行的話,直接接上去會把兩把金鑰黏成一行,兩把都失效。
		[ -s "$KEYS" ] && [ -n "$(tail -c 1 "$KEYS")" ] && echo >> "$KEYS"
		printf '%s\n' "$PUBKEY" >> "$KEYS" || { log_error "寫不進 $KEYS"; exit 1; }
		log_success "金鑰已加入"
	fi
	# SELinux 開著的系統(RHEL 系),標籤不對的話 sshd 讀不到這個檔,金鑰就是登不進去。
	have restorecon && restorecon -R "$HOME/.ssh" 2>/dev/null
fi

# ── SSH 設定 ───────────────────────────────────────────────────────────
#
# 只在「已經有金鑰可用」時才關掉密碼登入。順序反過來的話,
# 一旦公鑰沒帶成功,你就把自己鎖在門外了 —— 而這台正是你用來繞過封鎖的機器。

reload_sshd() {
	# 每一種都可能「指令在、服務名稱不對」,所以一路試到成功為止。
	if have systemctl; then
		$SUDO systemctl reload ssh 2>/dev/null && return 0
		$SUDO systemctl reload sshd 2>/dev/null && return 0
	fi
	have rc-service && $SUDO rc-service sshd reload >/dev/null 2>&1 && return 0
	have sv && $SUDO sv reload sshd >/dev/null 2>&1 && return 0
	have rcctl && $SUDO rcctl reload sshd >/dev/null 2>&1 && return 0
	if have service; then
		$SUDO service sshd reload >/dev/null 2>&1 && return 0
		$SUDO service ssh reload >/dev/null 2>&1 && return 0
	fi
	for pidfile in /run/sshd.pid /var/run/sshd.pid; do
		[ -r "$pidfile" ] && $SUDO kill -HUP "$(cat "$pidfile")" 2>/dev/null && return 0
	done
	# 都不行就直接找:最老的那個 sshd 是負責聽連線的,HUP 只會讓它重讀設定。
	have pgrep && $SUDO kill -HUP "$(pgrep -o -x sshd)" 2>/dev/null && return 0
	return 1
}

harden() {
	conf=/etc/ssh/sshd_config
	dropin=/etc/ssh/sshd_config.d/99-network-switcher.conf
	settings='# Network Switcher 跳板主機
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin prohibit-password
# sshuttle 的連線會閒置,沒有這兩行會被中間設備靜默斷掉,
# 症狀是跳板「用一用就掉」。
ClientAliveInterval 30
ClientAliveCountMax 6'
	if grep -rqs 'Network Switcher 跳板主機' "$conf" /etc/ssh/sshd_config.d &&
		$SUDO "$SSHD" -T 2>/dev/null | grep -qi '^passwordauthentication no'; then
		log_success "密碼登入之前就關掉了"
		return 0
	fi
	# 舊版 OpenSSH 不認得 KbdInteractiveAuthentication,一個字不認得就整份拒絕。
	if ! $SUDO "$SSHD" -T -o KbdInteractiveAuthentication=no >/dev/null 2>&1; then
		settings="$(printf '%s\n' "$settings" | sed 's/^KbdInteractive/ChallengeResponse/')"
	fi

	if grep -qiE '^[[:space:]]*Include[[:space:]]+"?/etc/ssh/sshd_config\.d/' "$conf" 2>/dev/null; then
		target="$dropin"
		# sshd 對每個選項只認**第一次**出現的值,而檔案照名稱排序。雲端映像檔常帶一個
		# 50-cloud-init.conf 寫著 PasswordAuthentication yes,排在 99 前面就贏了。
		target=/etc/ssh/sshd_config.d/00-network-switcher.conf
		$SUDO rm -f "$dropin"
		printf '%s\n' "$settings" | $SUDO tee "$target" >/dev/null
	else
		# 沒有 Include 的系統(RHEL 8、Amazon Linux 2…),放在 sshd_config.d 裡的檔案
		# 根本不會被讀 —— 看起來設好了,密碼登入其實還開著。改寫在主設定的最前面。
		target="$conf"
		$SUDO cp -p "$conf" "$conf.network-switcher.bak" || return 1
		{ printf '%s\n# Network Switcher 結束\n\n' "$settings"; $SUDO cat "$conf.network-switcher.bak"; } |
			$SUDO tee "$conf" >/dev/null
	fi

	undo() {
		if [ "$target" = "$conf" ]; then $SUDO cp -p "$conf.network-switcher.bak" "$conf"
		else $SUDO rm -f "$target"; fi
	}
	if ! $SUDO "$SSHD" -t 2>/dev/null; then
		undo
		log_warn "sshd 設定檢查沒過,已還原,維持原設定"
		return 1
	fi
	# 問 sshd 自己最後算出來是什麼,不要相信「檔案寫進去了」。
	if ! $SUDO "$SSHD" -T 2>/dev/null | grep -qi '^passwordauthentication no'; then
		undo
		log_warn "這台的設定讓密碼登入關不掉,已還原"
		return 1
	fi
	reload_sshd || { log_warn "設定好了,但沒辦法讓 sshd 重新載入;重開主機後生效"; return 0; }
	log_success "已關閉密碼登入,保留金鑰登入"
}

SSHD="$(command -v sshd || true)"
if [ "$KEEP_PASSWORD" = 1 ]; then
	log_info "先不關密碼登入,等確認金鑰登得進來再說"
elif [ -z "$SSHD" ] || [ ! -f /etc/ssh/sshd_config ]; then
	log_warn "這台用的不是 OpenSSH,登入方式請到它自己的管理介面調整"
elif [ "$PRIVILEGED" = 0 ]; then
	log_warn "$(id -un) 沒有免密碼的 sudo,不動 SSH 設定"
elif ! grep -qE '(ssh-|ecdsa-|sk-)[^ ]+ AAAA' "$KEYS" 2>/dev/null; then
	log_warn "主機上沒有有效的金鑰,不動 SSH 設定"
else
	harden || true
fi

# ── 對外連線 ───────────────────────────────────────────────────────────
# sshuttle 不需要開 IP 轉發(它在使用者空間收發),所以這裡不動核心參數。
# 用 python3 試,不用 curl:前面已經確定有它,而精簡的系統不一定有 curl。
if python3 -c 'import socket; socket.create_connection(("1.1.1.1", 443), 8)' 2>/dev/null; then
	log_success "對外連線正常"
else
	log_warn "連不到外面 —— 跳板轉出去的流量也會不通"
fi
log_success "跳板主機準備完成"
