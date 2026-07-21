#!/bin/bash
# Phase 0 安全加固 — 203.0.113.10 (dns.example.com)
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

echo "### 1. 啟動防火牆自動回滾保險 (5 分鐘)"
setsid nohup bash -c 'sleep 300; ufw --force disable; logger -t harden "WATCHDOG: ufw disabled"' \
  >/dev/null 2>&1 </dev/null &
WATCHDOG=$!
echo "    watchdog pid=$WATCHDOG"

echo "### 2. 安裝 fail2ban"
apt-get install -y -qq fail2ban >/dev/null
cat > /etc/fail2ban/jail.local <<'EOF'
[DEFAULT]
bantime  = 1h
findtime = 10m
maxretry = 6
backend  = systemd

[sshd]
enabled = true
port    = 22
EOF
systemctl enable --now fail2ban >/dev/null 2>&1
systemctl restart fail2ban

echo "### 3. 收緊 SSH"
cat > /etc/ssh/sshd_config.d/99-harden.conf <<'EOF'
PermitRootLogin prohibit-password
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitEmptyPasswords no
MaxAuthTries 3
LoginGraceTime 30
X11Forwarding no
AllowTcpForwarding yes
EOF
sshd -t && systemctl reload ssh
echo "    sshd 設定驗證通過並已重載"

echo "### 4. 防火牆規則"
ufw --force reset >/dev/null 2>&1
ufw default deny incoming >/dev/null
ufw default allow outgoing >/dev/null
ufw limit 22/tcp   comment 'SSH (rate limited)' >/dev/null
ufw allow 80/tcp   comment 'HTTP - Let us Encrypt' >/dev/null
ufw allow 443/tcp  comment 'DoH' >/dev/null
ufw allow 8443/tcp comment 'DoH backup port' >/dev/null
ufw --force enable >/dev/null
echo "    已啟用"

echo "### 5. 自動安全更新"
cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
EOF
systemctl enable --now unattended-upgrades >/dev/null 2>&1 || true

echo
echo "=========== 結果 ==========="
ufw status verbose | head -20
echo "--- fail2ban ---"
fail2ban-client status sshd 2>/dev/null | head -6 || echo "(啟動中)"
echo "--- sshd 有效設定 ---"
sshd -T | grep -E '^(permitrootlogin|passwordauthentication|kbdinteractiveauthentication|maxauthtries)'
echo "--- watchdog 仍在倒數,連線確認後會取消 ---"
