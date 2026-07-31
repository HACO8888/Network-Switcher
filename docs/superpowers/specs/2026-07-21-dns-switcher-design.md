# Network Switcher 設計文件

日期：2026-07-21

## 問題

校網封鎖 DNS，導致無法使用校外的 DNS 服務。實測結果：

| Port | 校網 → 外部 | 說明 |
|---|---|---|
| 53（UDP/TCP）| ❌ 僅放行 192.0.0.0/16 | 只有校內 resolver 可用 |
| 853（DoT 標準埠）| ❌ 全擋 | 明確針對加密 DNS |
| 5353 | ❌ 全擋 | |
| 52 / 80 / 443 / 8443 | ✅ 通 | |

結論：**DoH over 443 是唯一穩定可行的加密 DNS 路徑**。原本「架在 port 52」的構想雖然埠是通的，但流量未加密、且校方隨時可加封；443 的 DoH 與一般 HTTPS 無法區分。

補充實測：`192.168.1.1` 是使用者自己的 UniFi 閘道（DHCP `domain_name = lan.example.com`），不是校方設備。校方 resolver 為 `192.0.2.1` / `192.0.2.2`。

## 目標

macOS 選單列 App，一鍵切換四種 DNS 模式。

| 模式 | 用途 | 實作 |
|---|---|---|
| 🎓 校內解析器 | 解析校內限定資源 | `networksetup` → `192.0.2.1`, `192.0.2.2` |
| 🕳️ 挖地道 | 自架加密 DNS | `networksetup` → `127.0.0.1`（本機 DoH 轉發器 A）|
| 🛰️ 牆外的世界 | 公開加密 DNS | `networksetup` → `127.0.0.2`（本機 DoH 轉發器 B）|
| 🔄 原始狀態 | 還給 DHCP | `networksetup ... Empty` |

## 架構

三個獨立單元，介面清楚：

### 1. 伺服器（203.0.113.10 / `dns.example.com`）

- **AdGuard Home**：DoH endpoint `https://dns.example.com/dns-query`（443），附帶廣告過濾與 Web UI
- **憑證**：Let's Encrypt（certbot standalone，HTTP-01 走 80）
- **明文 53 只綁 `127.0.0.1`** —— 不對外開放，避免成為 open resolver 被拿去做 DNS 放大攻擊
- **Web UI 只綁 `127.0.0.1:3000`** —— 管理時走 SSH 隧道進去
- 開啟 AdGuard Home 內建 ratelimit

### 2. 本機 DoH 轉發器（macOS，常駐）

兩個常駐實例，分別綁在不同 loopback 位址：

| 實例 | 監聽 | 上游 |
|---|---|---|
| A | `127.0.0.1:53` | `https://dns.example.com/dns-query` |
| B | `127.0.0.2:53` | Cloudflare + Google DoH |

**兩個都常駐** → 模式切換退化成「只改 `networksetup`」，不需要重啟或重設定任何服務。這大幅簡化了特權元件。

**Bootstrap 死鎖（關鍵）**：當系統 DNS 指向 `127.0.0.1` 時，轉發器自己要解析上游主機名（`dns.example.com`）也會查到自己 → 死鎖。而預設的 bootstrap resolver（`8.8.8.8:53`、`9.9.9.9:53`）正是校網擋掉的。雙重防護：

1. `/etc/hosts` 釘死 IP：
   ```
   203.0.113.10  dns.example.com
   1.1.1.1        cloudflare-dns.com
   8.8.8.8        dns.google
   ```
2. 轉發器明確指定 `--bootstrap 192.0.2.1:53,1.1.1.1:53`（校內 resolver 優先，離開校網時 fallback）

### 3. 特權元件與選單列 App

使用者選擇「正規特權助手」，但這台 Mac **沒有任何 code signing 身分**（`security find-identity` → 0 valid identities），而 `SMAppService` 註冊特權 daemon 需要有效簽章。因此採用**架構等價、不需簽章**的做法：

- **root LaunchDaemon**（`/Library/LaunchDaemons/`），由一次性 `sudo ./install.sh` 安裝
- App ↔ daemon 走 unix domain socket（`/var/run/dnsswitcher.sock`，權限 `0660`，群組 `admin`）
- Daemon 只接受**四個固定模式字串**的白名單，收到後執行對應的 `networksetup` 呼叫。不接受任意參數 → 無指令注入面
- 選單列 App（SwiftUI `MenuBarExtra`，`LSUIElement`）完全不需要 root

差異僅在「註冊方式」：`SMAppService` → 安裝腳本。執行期行為（root daemon 常駐、切換零密碼）完全相同。

## 資料流

```
使用者點選單
  → App 寫入 socket: "mode=tunnel"
  → daemon 驗證白名單
  → networksetup -setdnsservers <active service> 127.0.0.1
  → daemon 回傳目前狀態
  → App 更新選單勾選狀態
```

App 啟動時與每次選單開啟時，向 daemon 查詢目前實際的 DNS 設定來決定勾選哪一項（而非信任自己的快取），避免使用者從系統設定手動改動後狀態不同步。

## 錯誤處理

| 情況 | 行為 |
|---|---|
| daemon 未安裝 / socket 不存在 | 選單顯示「助手未安裝」，提供安裝說明 |
| 轉發器沒在跑 | 切換到該模式前先健康檢查（送一個測試查詢），失敗則顯示警告而非靜默切換 |
| 網路服務判斷 | 以目前有預設路由的介面為準（本機是 `en7`），而非寫死 Wi-Fi |
| 切換失敗 | 保留原設定，選單顯示錯誤，不留下半套狀態 |

## 測試

- 轉發器：對 `127.0.0.1` / `127.0.0.2` 各送一次查詢，比對回應
- 四個模式各切一次，用 `scutil --dns` 驗證實際生效值
- Bootstrap 死鎖回歸測試：在「挖地道」模式下重啟轉發器，確認仍能解析
- daemon 白名單：送非白名單字串，確認被拒絕

## 範圍外（v1 不做）

- **SSH 隧道備援**：443 實測穩定，自動偵測 + 故障切換的複雜度不值得。留到 v2
- iOS / iPadOS 描述檔：伺服器架好後本來就能用，不屬於本 App 範圍
- 自訂模式編輯 UI：四個模式寫死在設定檔即可

## 待辦相依

- [x] `dns.example.com` A 記錄 → `203.0.113.10`（灰雲，未經 Cloudflare proxy）
- [ ] AAAA 記錄 → `2a0f:85c1:390:aa0b::2`（可選）
- [x] VM 443 / 80 可從校網連通（實測通過）
