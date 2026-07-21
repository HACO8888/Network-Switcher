# DNS Switcher

校網封鎖 DNS,這是繞過它的兩件東西:一台自架的加密解析器,和一個切換模式的 macOS 選單列 App。

## 校網實測

| Port | 校網可用 | 說明 |
|---|---|---|
| 53 | 僅 192.0.0.0/16 | 只有校內 resolver 通得過 |
| 853 | ❌ | DoT 標準埠被明確封鎖 |
| 5353 | ❌ | |
| 52 / 80 / 443 / 8443 | ✅ | |

所以走 **DoH over 443** — 和一般 HTTPS 流量無法區分。

## 四個模式

| 模式 | DNS | 用途 |
|---|---|---|
| 🎓 校內解析器 | 192.0.2.1 / .2 | 解析校內限定資源 |
| 🕳️ 挖地道 | 127.0.0.1 → `dns.example.com` | 自架加密 DNS |
| 🛰️ 牆外的世界 | 127.0.0.2 → Cloudflare + Google | 公開加密 DNS |
| 🔄 原始狀態 | DHCP | 還原 |

## 安裝

```sh
./build.sh
sudo ./install.sh
```

不需要任何第三方套件 — 轉發器是這個專案自己的 Swift 程式。

移除:`sudo ./uninstall.sh`

## 架構

```
選單列 App(一般權限)
      │ unix socket /var/run/tw.haco.dnsswitcher.sock (0660, group admin)
      ▼
helper daemon(root)
      │ networksetup -setdnsservers
      ▼
系統 DNS ──▶ 127.0.0.1  forwarder ──DoH 443──▶ dns.example.com
         └─▶ 127.0.0.2  forwarder ──DoH 443──▶ Cloudflare / Google
```

兩個轉發器都常駐,切換只是改 `networksetup` 指向哪個位址 —— 不需要重啟或重設定任何服務。

### 為什麼不用 SMAppService

`SMAppService` 註冊特權 daemon 需要有效的 code signing 身分,這台機器沒有。改用一次性 `sudo ./install.sh` 安裝 LaunchDaemon,執行期行為完全相同:root daemon 常駐、切換零密碼、App 本身不需要特權。

### 為什麼自己寫轉發器

原本要用 `cloudflared proxy-dns`,但**該功能在 cloudflared 2026.2.0 已被移除**。
`dnsproxy` 不在 Homebrew,`dnscrypt-proxy` 的自訂伺服器要先產生 `sdns://` stamp。

DoH 本質是把原始 DNS 封包 POST 出去再收回來 —— 不需要解析封包內容,
所以 `Sources/Forwarder` 用 Network.framework 寫了一支,約一百行,UDP + TCP 都支援,零外部相依。

### Bootstrap 死鎖

轉發器啟動時系統 DNS 已經指向它自己,要解析上游主機名就會死鎖。`install.sh` 在 `/etc/hosts` 釘死三個上游 IP 打斷循環。**伺服器換 IP 時要一起改這裡。**

## 伺服器端

`dns.example.com` = 203.0.113.10 (Ubuntu 24.04)

| 協定 | Port | 對外 |
|---|---|---|
| DoH | 443 | ✅ Caddy 終端 TLS,反向代理到 AdGuard Home |
| DoT | 853/tcp | ✅ AdGuard Home 直接處理 |
| DoQ | 853/udp | ✅ |
| 明文 DNS | 53 | ❌ 防火牆擋住 — 不當開放解析器 |

憑證由 Caddy 取得,`sync-dns-cert.timer` 每日同步給 AdGuard Home,續期後自動跟上。

管理介面只綁 `127.0.0.1:3001`,要進去:

```sh
ssh -L 3001:127.0.0.1:3001 root@203.0.113.10
# 然後開 http://127.0.0.1:3001
```

### 網站

`https://dns.example.com` 有三路比對查詢和快取清除工具。整頁不載入任何外部資源 —— 會打開這頁的人通常正好 DNS 壞掉。

- `server/portal/api.py` — 後端(綁 127.0.0.1:8080,Caddy 代理 `/api/*`)
- `server/portal/index.html` — 前端
- `server/harden.sh` — 系統加固(ufw / fail2ban / SSH 收緊)

Google 的快取清除需要人工通過驗證碼,無法自動化,頁面只幫你把表單填好。
