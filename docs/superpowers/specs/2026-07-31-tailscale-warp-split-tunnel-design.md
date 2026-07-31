# WARP 共存:Tailscale 控制平面走自家跳板

2026-07-31

> **這份規格只涵蓋當天的第一輪。** 同一天後續還做了四件不在這裡的事,理由都寫進 README:
> DERP 也被 SNI 過濾(只導控制平面不夠)、跳板改成自動偵測、移除「校內解析器」與
> 「挖地道」兩個 DNS 模式、選單改成狀態優先並加上路由管理視窗。
> 以 README 為準。

## 目標

一般流量從 Cloudflare WARP 出去,Tailscale 控制平面與**指定的目的地**從自家跳板
`203.0.113.10` 出去,tailnet 內部通訊維持直連。

## 為什麼需要

Tailscale 的控制平面在這兩條線路上都被 reset,不是只有校網:

```
# 家用線路 192.168.1.x,WARP 未連
read tcp 192.168.1.101:63218->192.200.0.111:443: read: connection reset by peer
```

跳板開起來之後同一台機器立刻登入成功:

| 檢查 | 結果 |
|---|---|
| `tailscale status` | `Running`,suffix `tailnet-example.ts.net`,peers 全數可見 |
| 一般流量出口 | `198.51.100.7`(本地 ISP)—— 沒被導進跳板 |
| 路由表上的目的地 | `cloudflare-dns.com` → `remote=104.16.248.249`,確實走跳板 |

## 實測到的三件事(決定了設計範圍)

**1. WARP 的 split tunnel 本機改不動。** 帳號是 Team(org `<your-org>`),
`warp-cli tunnel host add` 回 `Error: Invalid account type`,`warp-cli settings`
裡每一條 split tunnel 與 fallback domain 都標 `(network policy)`。
所以那張表**必須在 Zero Trust 後台設**,選單列 App 按不到。

**2. `ts.net` 的解析是 Tailscale 自己接管的。** `/etc/resolver` 目錄根本不存在,
Tailscale 起來後 `scutil --dns` 直接多出兩筆:

```
resolver #1   search domain[0]: tailnet-example.ts.net   nameserver[0]: 100.100.100.100   if_index: 34 (utun11)
resolver #3   domain: tailnet-example.ts.net.            nameserver[0]: 100.100.100.100
```

所以本機**不做** `/etc/resolver/ts.net`,寫了只會跟 Tailscale 自己的管理打架。
那張表的 `ts.net → 100.100.100.100` 是 **WARP 側**的 Local Domain Fallback,
用途是 WARP 接管 DNS 時別把 `ts.net` 送去 Cloudflare Gateway。

**3. helper 不會被 WARP 弄壞。** WARP 連線期間觀察 90 秒,
`/var/log/networkswitcher-helper.log` 一行都沒寫,`NetworkService.resolve()`
照樣解出 `USB 10/100/1G/2.5G LAN`。README 記錄的 Surfshark 那個坑不會重演,
不需要「WARP 上線就放手」的規則。

## 範圍 A — Cloudflare Zero Trust device policy(不在這個 repo)

後台手動設定,一次性。**不開 API token** —— 能寫 device policy 的 token
可以改動整個組織的裝置政策,為了九條設定值開這種權限不划算。

### Split Tunnels → Exclude,新增 IP

| Address | 說明 |
|---|---|
| `fd7a:115c:a1e0::/48` | Tailscale IPv6 ULA(資料平面) |
| `192.200.0.0/24` | Tailscale 控制平面 IPv4 |
| `2606:B740:49::/48` | Tailscale 控制平面 IPv6 |
| `199.165.136.0/24` | Tailscale logging IPv4 |
| `2606:B740:1::/48` | Tailscale logging IPv6 |
| `203.0.113.10/32` | **自家跳板主機** |

`100.64.0.0/10`(Tailscale CGNAT)政策裡已經有了,不用重複加。

兩個容易出錯的地方:

- 現有政策裡有 `192.0.0.0/24`,那**不是** `192.200.0.0/24`。看漏會以為已經設好。
- `203.0.113.10/32` 不在 Tailscale 官方文件的表上,但必須加:
  不排除的話 sshuttle 的 SSH 連線會包在 WARP 裡面,變成隧道套隧道 ——
  自家跳板的意義就是不依賴 WARP,結果反而綁在一起。校網 22 埠是通的。

### Split Tunnels → Exclude,新增網域

`controlplane.tailscale.com` · `login.tailscale.com` · `log.tailscale.com` · `api.tailscale.com`

### Local Domain Fallback,新增

`ts.net` → `100.100.100.100`

## 範圍 B — Network-Switcher(這個 repo)

不新增模式。現有 `smart` 的語意就是「只有指定目的地走跳板」,缺的只有種子資料。

### B1 種子要能套進既有安裝(唯一的真實缺陷)

`Relay.readList` 只在檔案不存在或內容為空時才回傳 seed:

```swift
return items.isEmpty ? seed : items
```

`relay-routes.txt` 與 `relay-watch.txt` 都已經有內容,所以光是在 `seedRoutes`
新增條目,這台機器永遠吃不到。改成**種子與檔案內容取聯集**,讓 `routes()`
與 `watchList()` 一律包含種子。副作用是使用者手動刪掉的種子會被加回來 ——
可以接受,種子代表的是「已知被擋的基礎設施」,不是使用者偏好。

新增的種子:

- `seedRoutes` += `199.165.136.0/24`(`log.tailscale.com` 解到 `199.165.136.100`)
- `seedWatch` += `log.tailscale.com`

### B2 選單與文件用字

`smart` 目前寫「只有被擋的目的地走跳板」,看不出它涵蓋 Tailscale 控制平面。
改成「Tailscale 控制平面 + 你指定的目的地」。README 補一節說明 WARP 共存的分工。

### B3 存檔的跳板模式

`relay-mode.txt` 原本是 `all`,helper 重啟時 `restoreSavedMode()` 會用 `0/0`
把所有 TCP 導進跳板 —— 正是這個設計要避免的雙重隧道。
驗證過程中已改為 `smart`,實作時確認它維持 `smart`。

## 明確不做

| 不做 | 理由 |
|---|---|
| `smart` 套用 `bypassSubnets` | smart 只導清單上的目的地,`100.64/10` 本來就抓不到,加了是空操作;而且會擋掉「刻意把某個 RFC1918 位址導過去」的正當用法(`Relay.swift:172` 的既有判斷是對的) |
| IPv6 網段進 sshuttle 路由或 `-x` | sshuttle 這邊只送 IPv4 路由,v6 流量不經過它。`2606:B740::/48` 兩條與 `fd7a:115c:a1e0::/48` 只做 WARP 側排除,不必驗證 sshuttle 的 pf IPv6 路徑 |
| 自製 `/etc/resolver/ts.net` | Tailscale 自己管,見上面實測 |
| 新增第四個跳板模式 | 與 `smart` 的差別只有種子清單,不是新機制 |
| 修 WARP 在家用線路上不穩 | 這條線路逐連線輪替 WAN 出口(量到 `198.51.100.7` / `198.51.100.23` / `198.51.100.41`),WARP 連得上但沒有 egress。校網是單一出口、使用者實測可用,不影響這個設計 |

## 驗收

跳板 `smart` + WARP 連線的狀態下:

1. `tailscale status` 是 `Running`,peers 看得到
2. `https://www.cloudflare.com/cdn-cgi/trace` 回 `warp=on`,且 `ip=` 不是 `203.0.113.10`
   —— 用 `warp=` 而不是比對 IP:出口 IP 不是跳板,推不出它就是走了 WARP
3. `dig +short <自己>.tailnet-example.ts.net` 解得到 `100.x.y.z`
4. `Relay.routes()` 含 `192.200.0.0/24` 與 `199.165.136.0/24`
5. helper 重啟後跳板自動回到 `smart`
6. `/var/log/networkswitcher-helper.log` 沒有「解不出網路服務」

`scripts/verify-split.sh` 把 1–4 跑成一份輸出,並逐條檢查 WARP 的排除清單。

它**不會**驗證的一件事:控制平面那條只證明「連得到」,不證明走的是跳板。
WARP 沒排除控制平面時,同一條檢查照樣 200,只是走 WARP。要分辨路徑
得看排除清單那節有沒有全綠。

## 未驗證的風險

**sshuttle 的 pf 重導與 WARP 的 packet tunnel 同時開,沒測過。** 家用線路上
WARP 沒有 egress,測不出有意義的結果。要在校網(或任何 WARP 正常的線路)上
跑一次 `scripts/verify-split.sh` 才算數。若兩者衝突,退路是把 Tailscale
控制平面留在 WARP 裡(不加那幾條 exclude),跳板只留給 WARP 蓋不到的目的地。
