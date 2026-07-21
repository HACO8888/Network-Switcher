#!/bin/bash
# 讓解析器支援所有加密協定 — DoH(已有) + DoT(853/tcp) + DoQ(853/udp)
# 憑證沿用 Caddy 取得的 Let's Encrypt,用 timer 定期同步(續期後自動跟上)。
set -euo pipefail
DOMAIN=dns.example.com
CADDY_DIR=/var/lib/caddy/.local/share/caddy/certificates/acme-v02.api.letsencrypt.org-directory/$DOMAIN
AG_DIR=/opt/AdGuardHome/certs

echo "### 1. 憑證同步腳本"
cat > /usr/local/bin/sync-dns-cert.sh <<EOF
#!/bin/bash
# 把 Caddy 取得的憑證同步給 AdGuard Home;內容有變才重啟。
set -euo pipefail
SRC_CRT="$CADDY_DIR/$DOMAIN.crt"
SRC_KEY="$CADDY_DIR/$DOMAIN.key"
DST_CRT="$AG_DIR/live.crt"
DST_KEY="$AG_DIR/live.key"
[ -r "\$SRC_CRT" ] || { echo "找不到 Caddy 憑證"; exit 1; }
if ! cmp -s "\$SRC_CRT" "\$DST_CRT" 2>/dev/null; then
  install -m 644 "\$SRC_CRT" "\$DST_CRT"
  install -m 600 "\$SRC_KEY" "\$DST_KEY"
  systemctl restart AdGuardHome
  echo "憑證已更新,AdGuard Home 已重啟"
else
  echo "憑證未變動"
fi
EOF
chmod 755 /usr/local/bin/sync-dns-cert.sh
mkdir -p $AG_DIR
/usr/local/bin/sync-dns-cert.sh

echo "### 2. 每日檢查 timer"
cat > /etc/systemd/system/sync-dns-cert.service <<'EOF'
[Unit]
Description=Sync Caddy certificate to AdGuard Home
[Service]
Type=oneshot
ExecStart=/usr/local/bin/sync-dns-cert.sh
EOF
cat > /etc/systemd/system/sync-dns-cert.timer <<'EOF'
[Unit]
Description=Daily certificate sync for AdGuard Home
[Timer]
OnCalendar=daily
RandomizedDelaySec=1h
Persistent=true
[Install]
WantedBy=timers.target
EOF
systemctl daemon-reload
systemctl enable --now sync-dns-cert.timer >/dev/null 2>&1

echo "### 3. 開啟 DoT / DoQ,換上正式憑證"
python3 - <<PYEOF
import pathlib, re
p = pathlib.Path("/opt/AdGuardHome/AdGuardHome.yaml"); s = p.read_text()
s = re.sub(r"^  port_dns_over_tls: \d+\$", "  port_dns_over_tls: 853", s, count=1, flags=re.M)
s = re.sub(r"^  port_dns_over_quic: \d+\$", "  port_dns_over_quic: 853", s, count=1, flags=re.M)
s = re.sub(r"^  certificate_path: .*\$", "  certificate_path: $AG_DIR/live.crt", s, count=1, flags=re.M)
s = re.sub(r"^  private_key_path: .*\$", "  private_key_path: $AG_DIR/live.key", s, count=1, flags=re.M)
p.write_text(s)
PYEOF
grep -E "port_dns_over|certificate_path|private_key_path|port_https" /opt/AdGuardHome/AdGuardHome.yaml
systemctl restart AdGuardHome; sleep 5
echo "AdGuard: $(systemctl is-active AdGuardHome)"

echo "### 4. 防火牆放行 853"
ufw allow 853/tcp comment 'DNS-over-TLS' >/dev/null
ufw allow 853/udp comment 'DNS-over-QUIC' >/dev/null

echo
echo "=========== 驗證 ==========="
echo "--- 監聽 ---"; ss -tulnp | grep -E ':(443|853|8053|53)\s' | awk '{print "  "$1" "$5}'
echo "--- DoT 握手測試 ---"
timeout 8 openssl s_client -connect 127.0.0.1:853 -servername $DOMAIN </dev/null 2>/dev/null \
  | openssl x509 -noout -subject -issuer 2>/dev/null || echo "  ❌ DoT 握手失敗"
