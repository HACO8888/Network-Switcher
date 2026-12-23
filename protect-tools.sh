#!/bin/bash
# 把 Homebrew 裝的工具複製一份到只有 root 改得動的地方,助手之後只用這一份。
# 由 install.sh 呼叫,要用 root 跑。
#
# 為什麼:助手是常駐的 root 服務,而 Homebrew 的檔案屬於**使用者自己的帳號**。直接執行的話,
# 任何以你身分執行的程式只要改掉 /opt/homebrew/bin/sshuttle,下一次開跳板就拿到 root ——
# 不用密碼,也不會有任何提示。
#
# 代價是 `brew upgrade` 之後不會自動跟上,要重跑一次安裝。
set -euo pipefail

DEST="${1:-/usr/local/libexec/networkswitcher-tools}"
PARENT="$(dirname "$DEST")"
[ "$(id -u)" = 0 ] || [ -n "${NS_TEST:-}" ] || { echo "要用 root 執行"; exit 1; }

note() { echo "  $*"; }
brew_path() { # $1=名稱
	local p
	for p in "/opt/homebrew/$1" "/usr/local/$1"; do [ -e "$p" ] && { echo "$p"; return 0; }; done
	return 1
}

mkdir -p "$PARENT"
if [ -z "${NS_TEST:-}" ]; then chown root:wheel "$PARENT"; chmod 755 "$PARENT"; fi
# 先在旁邊做好再換上去:做到一半失敗的話,舊的還能用。
NEW="$(mktemp -d "$PARENT/.networkswitcher-tools.XXXXXX")"
trap 'rm -rf "$NEW"' EXIT
mkdir "$NEW/lib"

# 把執行檔裡寫死的 Homebrew 路徑改掉(長度不變,才能直接覆蓋)。
#
# 只搬檔案是不夠的:gnutls 用的 p11-kit 會照編進去的路徑,自己去 Homebrew 載入外掛 ——
# 主程式與函式庫都換成受保護的了,最後還是載入了一個使用者改得動的 .dylib。
# /var/empty 是系統保證空的、只有 root 能動的目錄,指過去就是「沒有外掛」。
seal() {
	/usr/bin/perl -0777 -pi -e 's{/opt/homebrew/}{/var/empty/nsw}g; s{/usr/local/(?=Cellar/|etc/|lib/|opt/|share/)}{/var/empty/}g' "$1"
}

# 複製執行檔與它用到的所有非系統函式庫,並把引用改成相對路徑。
bundle() { # $1=來源執行檔
	local name dep base file target ref
	name="$(basename "$1")"
	cp -L "$1" "$NEW/$name"
	local queue=("$NEW/$name")
	while [ ${#queue[@]} -gt 0 ]; do
		target="${queue[0]}"
		queue=("${queue[@]:1}")
		chmod u+w "$target"
		while read -r dep; do
			case "$dep" in /usr/lib/*|/System/*|@*|"") continue ;; esac
			base="$(basename "$dep")"
			file="$NEW/lib/$base"
			if [ ! -e "$file" ]; then
				cp -L "$dep" "$file"
				queue+=("$file")
			fi
			case "$target" in "$NEW/lib/"*) ref="@loader_path/$base" ;; *) ref="@loader_path/lib/$base" ;; esac
			install_name_tool -change "$dep" "$ref" "$target" 2>/dev/null
		done < <(otool -L "$target" | sed 1d | awk '{print $1}')
		case "$target" in "$NEW/lib/"*) install_name_tool -id "@loader_path/$(basename "$target")" "$target" 2>/dev/null ;; esac
	done
}

for tool in wireguard-go wg openconnect; do
	if src="$(brew_path "bin/$tool")"; then
		bundle "$src"
		note "✓ $tool"
	else
		note "- $tool 沒有安裝,略過"
	fi
done
for f in "$NEW"/lib/* "$NEW"/wireguard-go "$NEW"/wg "$NEW"/openconnect; do
	[ -f "$f" ] || continue
	seal "$f"
	# 改過內容,原本的簽章就失效了,Apple Silicon 會直接拒絕執行。
	codesign --force --sign - "$f" 2>/dev/null
done
# 根憑證也不用 Homebrew 那份:改得動它的人就能冒充學校的 VPN 主機。直接從系統匯出。
/usr/bin/security find-certificate -a -p /System/Library/Keychains/SystemRootCertificates.keychain > "$NEW/roots.pem"

# sshuttle 是 Python 寫的,連直譯器都要換成使用者改不動的那個。
# Homebrew 本身就需要 Command Line Tools,所以有 sshuttle 的機器一定有它。
PYTHON=/Library/Developer/CommandLineTools/usr/bin/python3
if ! brew_path bin/sshuttle >/dev/null; then
	note "- sshuttle 沒有安裝,略過(跳板需要它)"
elif [ ! -x "$PYTHON" ]; then
	note "✗ 找不到 Command Line Tools 的 python3,跳板無法使用。先跑 xcode-select --install 再重裝"
else
	module="$(find -L "$(brew_path opt/sshuttle)/libexec/lib" -type d -path '*/site-packages/sshuttle' 2>/dev/null | head -1)"
	[ -n "$module" ] || { note "✗ 認不出 sshuttle 的安裝方式"; exit 1; }
	mkdir "$NEW/py"
	cp -RL "$module" "$NEW/py/"
	find "$NEW/py" -name __pycache__ -type d -prune -exec rm -rf {} +
	# 副檔名一定要是 .py:sshuttle 重新執行自己時靠它決定要不要在前面加上直譯器。
	cat > "$NEW/sshuttle.py" <<LAUNCH
#!$PYTHON -I
import os, sys
sys.dont_write_bytecode = True
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "py"))
from sshuttle.cmdline import main
sys.exit(main())
LAUNCH
	note "✓ sshuttle"
fi

[ -n "${NS_TEST:-}" ] || chown -R root:wheel "$NEW"
chmod -R u=rwX,go=rX "$NEW"
for f in wireguard-go wg openconnect sshuttle.py; do [ ! -f "$NEW/$f" ] || chmod 755 "$NEW/$f"; done
rm -rf "$DEST.old"
[ ! -e "$DEST" ] || mv "$DEST" "$DEST.old"
mv "$NEW" "$DEST"
rm -rf "$DEST.old"
trap - EXIT
