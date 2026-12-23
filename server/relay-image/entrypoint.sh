#!/bin/sh
# PUBLIC_KEY:允許登入的 SSH 公鑰(可以多行)。也可以直接放 /data/authorized_keys。
# PORT:      要聽的埠,預設 22。
set -eu

mkdir -p /data /run/sshd
if [ -n "${PUBLIC_KEY:-}" ]; then
	printf '%s\n' "$PUBLIC_KEY" > /data/authorized_keys
fi
if ! grep -qE '^(ssh-|ecdsa-|sk-)[^ ]+ AAAA' /data/authorized_keys 2>/dev/null; then
	echo "沒有可用的公鑰。加上 -e PUBLIC_KEY=\"ssh-ed25519 AAAA…\" 再啟動一次。" >&2
	echo "No usable public key. Start again with -e PUBLIC_KEY=\"ssh-ed25519 AAAA…\"." >&2
	exit 1
fi
# 主機金鑰放在 /data 才留得住。每次重建都換一把的話,用戶端會當成主機被冒充而拒絕連線。
[ -f /data/ssh_host_ed25519_key ] || ssh-keygen -q -t ed25519 -N "" -f /data/ssh_host_ed25519_key
chown root:root /data/authorized_keys /data/ssh_host_ed25519_key
chmod 644 /data/authorized_keys
chmod 600 /data/ssh_host_ed25519_key

# WSL 的開機工作沒辦法帶環境變數進來,所以埠也可以寫在檔案裡。
[ -n "${PORT:-}" ] || PORT="$(cat /data/port 2>/dev/null || echo 22)"
exec /usr/sbin/sshd -D -e -p "$PORT"
