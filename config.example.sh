# Network Switcher 部署設定 —— 複製成 config.sh 再填。
#
#   cp config.example.sh config.sh && $EDITOR config.sh
#
# config.sh 不進版控(見 .gitignore),因為裡面是你自己的主機位址。

# ── 跳板主機 ────────────────────────────────────────────────────────────
#
# 一台你能 SSH 進去的機器,放在會擋你的那個網路之外。
# sshuttle 會把選定的目的地透過它轉出去,所以它的網路品質就是你的網路品質。
# 需求極低:能 SSH、有 python3 就夠,1 vCPU / 512MB 跑得動。
#
# 還沒有機器的話見 docs/relay-host-setup.md。
RELAY_HOST="root@203.0.113.10"

# 跳板要用的 SSH 私鑰。helper 以 root 執行,所以這把鑰匙要 root 讀得到。
# 留空的話用安裝時那個使用者的 ~/.ssh/id_ed25519。
RELAY_KEY=""

# ── 加密 DNS ────────────────────────────────────────────────────────────
#
# 「牆外的世界」模式指向的 DoH 端點。用自己的網域 ——
# 公開供應商的名字(cloudflare-dns.com、dns.google …)常被 SNI 過濾直接切斷,
# 自架網域不在任何黑名單上,這是整個專案成立的前提。
DOH_URL="https://dns.example.com/world-query"

# 上面那個網域的 IP。轉發器啟動時系統 DNS 已經指向它自己,
# 要解析上游主機名就會死鎖 —— 這個值會被釘進 /etc/hosts 打斷循環。
# **伺服器換 IP 時記得改這裡。**
DOH_HOST="dns.example.com"
DOH_IP="203.0.113.20"
