# WireGuard、WARP、Tailscale 三者共存:由 helper 接手 WARP 的排除清單

2026-09-02

> 位址一律是文件用的範例值(RFC 5737)。實際的跳板主機與 WireGuard 端點
> 在 `config.sh` 與各 VPN 設定裡,不進版控。

## 目標

使用者同時開著 Cloudflare WARP(消費者版)、一到多條 WireGuard 管理隧道、
與 Tailscale 時,三者互不打斷,而且**不需要照 README 手動設任何 WARP 排除規則**。

## 起因:實測到的三件事

**1. WARP 一連上,WireGuard 隧道就死掉。** 分流隧道 `OFFICE 2`(AllowedIPs 只有四個
`192.168.50.x/32`,端點 `198.51.100.20:32857`)在 WARP 連線前後的量測:

| 經 WireGuard 的目的地 | WARP 關 | WARP 開 | WARP 開 + 端點排除 |
|---|---|---|---|
| `192.168.50.102` ping | 通,約 97 ms | 100% 掉包 | 通,約 62 ms |
| 1392 bytes 不分片探測 | 通 | 100% 掉包 | 通 |
| 一般流量 `warp=` | off | on | on |

原因是 `route -n get 198.51.100.20` 在 WARP 連線時回 `interface: utun12`(WARP 的介面):
WireGuard 的握手與資料被包進 WARP,對端收不到。把端點以 `/32` 加進 WARP 排除清單
(`warp-cli tunnel ip add-range`)後路由回到 `en0`,隧道立刻復活,一般流量仍走 WARP。
這跟 README 記載的「跳板主機必須排除,否則 SSH 被包進 WARP」是同一件事。

**2. helper 只剩 VPN 介面時會自我重啟。** 2026-09-01 15:49 到 19:32 的 log:

```
!! 三條路徑都解不出網路服務(預設路由=無 介面=utun4,utun9)
有預設路由卻解不出網路服務(第 4/5 次)
──── helper 啟動 ────
```

當時 Wi-Fi 沒有位址,只有 WireGuard 的 utun 還持有 `10.9.0.8`。
`NetworkService.liveInterfaces()` 把它算成「有網路」,於是「根本沒網路」被判成
「helper 壞了」,五次之後主動退出、launchd 重拉,四小時內重複三次。
沒有壞任何東西,但它把「沒網路」的靜默期變成一連串假警報。

**3. `networksetup` 看得到 VPN 服務。** `-listallnetworkservices` 列出 `OFFICE 2`、
`Full Tunnel`、`Tailscale` 等 NE 設定,而 `-getdnsservers "OFFICE 2"` 也回得出結果。
所以一條**全隧道**的 WireGuard 設定成為主要服務時,`reapplySavedMode()` 會把 DNS
寫到那個 VPN 服務上、並把 Wi-Fi 上的設定清掉。這一條**還沒重現**,只是從程式碼推出來的。

其他量到、但不在這次範圍內的事:WARP 連線時 `scutil --dns` 的 resolver #1 變成
WARP 的本機代理(`127.0.2.2`),App 的「牆外的世界」模式實際上被繞過,選單卻照樣顯示它。

## 環境事實(設計依據)

- WARP 是消費者版(`Account type: Free`),`warp-cli tunnel ip add-range` /
  `tunnel host add` 本機可用,**重複加同一條回 `Success`(冪等)**。
- 改設定後 WARP **有時**斷線(`Reason: Settings Changed`),有時不會。同一個 session
  兩種都遇到。所以改完設定不能假設它還連著,也不能假設它斷了。
- VPN 設定的端點不必碰鑰匙圈:`scutil --nc show <名稱>` 的 `RemoteAddress` 就是
  `host:port`。WireGuard App 與 defguard 都給得出;Surfshark 回 `Multiple endpoints`。
- `/Library/Preferences/com.apple.networkextension.plist` 雖然 root 可讀,但是
  NSKeyedArchiver 格式,不走它。
- **未驗證:** root 跑 `scutil --nc list` 是否看得到使用者建立的 VPN 設定。
  實作第一步就是在 helper 裡試,看不到就退回 `networksetup -listallnetworkservices`
  加 `scutil --nc show`(後者以名稱查,不需要先 list)。

## 設計

### 1. VPN 端點探索(新檔 `Sources/Helper/VPNEndpoints.swift`)

每分鐘自檢與網路變更時各跑一次:

1. 列出所有 VPN 型別的網路服務。
2. 跳過 Tailscale 自己的設定(provider `io.tailscale.ipn.macsys`)—— 它的位址
   由既有的 Tailscale 排除規則處理,而且它沒有單一端點。
3. 跳過 `RemoteAddress` 是 `Multiple endpoints` 的設定(Surfshark),log 一次就好。
4. 其餘取 `RemoteAddress`、去掉埠號。是主機名就解析成 IP;**解不出來就跳過並 log**,
   不猜、不留舊值。
5. 結果是一組 `/32`(IPv6 則 `/128`)。

**不管隧道有沒有連著都納入。** 排除一個沒在用的端點沒有副作用,
而在第一次握手前就排除,才擋得住「一連就死」。

### 2. WARP 調和(新檔 `Sources/Helper/WARP.swift`)

先決條件全部滿足才動,否則什麼都不做:`warp-cli` 存在、`registration show` 回 `Free`。
Team 帳號 log 一次「本機改不動,請照 README 在後台設」然後跳過 —— CLI 在那裡一律
回 `Invalid account type`。

**期望集合**由三部分組成:

| 來源 | 內容 |
|---|---|
| 探索到的 VPN 端點 | 第 1 節的結果 |
| 跳板主機 | `config.sh` 的 relay host,`/32` |
| Tailscale 固定項 | `fd7a:115c:a1e0::/48`、`2606:b740:49::/48`、`2606:b740:1::/48`;主機 `controlplane` / `login` / `log` / `api` `.tailscale.com`;fallback `ts.net → 100.100.100.100` |

第三部分就是 README「跟 Cloudflare WARP 共存」那一節現在要人手動設的東西;
使用者決定由 helper 全部接手,裝好就能用,不必先讀文件。

**只動自己加的。** helper 把它加過的每一條記進 `warp-excludes.txt`(state dir),
移除時只移除清單上有、期望集合裡已經沒有的項目。使用者或系統原本就有的規則
(例如預設的 RFC1918、`100.64.0.0/10`)一律不碰,也不記進清單 ——
記了就會在哪天「不再需要」時被誤刪。已存在於 WARP 的期望項目視為「已採用」,
不重複加、但要記進清單,這樣以後才管得到它。

**兩道硬性防護**,理由都在 README:

- **不加任何跟跳板路由重疊的網段。** IPv4 控制平面 `192.200.0.0/24` 與
  `199.165.136.0/24` 交給 sshuttle,在 WARP 排除會被它的路由切割蓋掉。
  期望集合裡任何一條若與 `Relay.routes()` 重疊,直接丟掉並 log。
- **不加 WARP 自己的解析器**(`cloudflare-dns.com` 及其位址)。

**批次改、改完對狀態。** 先讀 `warp-cli status` 記下是否 `Connected`,
把要加與要移的一次做完,然後若原本是連著的就 `warp-cli connect`。
`connect` 對已連線的 WARP 是無害的,所以「不確定有沒有斷」的正確動作是一律重連。
沒有變更時不呼叫 `connect`,免得每分鐘打擾它。

### 3. 「看起來有網路」不算 point-to-point 介面(`NetworkService.liveInterfaces`)

跳過帶 `IFF_POINTOPOINT` 的介面。判斷仍然是 `route != nil || !live.isEmpty`,
所以 PPPoE(`ppp0` 也是 point-to-point)靠預設路由照樣算「有網路」,自癒不受影響。
註解要把 2026-09-01 那幾行 log 寫進去,說明這條為什麼存在。

### 4. 全隧道 VPN 成為主要服務(先測,再決定做不做)

實作前先重現:連上一條全隧道的 WireGuard 設定,看 `reapplySavedMode()` 有沒有把
DNS 寫到 VPN 服務、把 Wi-Fi 清掉。

- **有** → `NetworkService.resolve()` 遇到主要服務是 VPN 型別時,改回主要**實體**介面
  對應的服務,VPN 服務永遠不寫。理由:VPN 推來的 DNS 是它自己的決定,
  我們的設定留在實體服務上,VPN 斷線時不必再搬一次。
- **沒有** → 這節刪掉,規格裡留一句「測過,沒事」。

### 5. 驗證

`scripts/verify-split.sh` 加一節「WireGuard」:

1. 每一個探索到的端點都在 `warp-cli tunnel ip list` 裡。
2. 每一條**已連線**的隧道,對它 AllowedIPs 內任一個已知主機 ping 得通,同時 `warp=on`。
   (AllowedIPs 讀不到 —— 在鑰匙圈裡 —— 所以第 2 點用 `netstat -rn` 上指向該 utun 的
   `/32` 路由當目標。)

裝好後手動跑一遍矩陣:WARP 開/關 × `OFFICE 2` 連/斷 × Tailscale。
Tailscale 那一軸要等系統擴充功能升級後卡住的 session 被重開機或
`launchctl kickstart -k system/com.apple.nesessionmanager` 解開才測得到。

## 明確不做

| 不做 | 理由 |
|---|---|
| Surfshark | 端點是 `Multiple endpoints`,拿不到;它本身就是全隧道商用 VPN,跟 WARP 二選一 |
| 選單顯示「WARP 接管了 DNS」 | 是 UI 真實性的問題,不是共存問題;另開一輪 |
| 讀鑰匙圈拿 AllowedIPs | 端點就夠了;AllowedIPs 屬於 WireGuard App,不該由 root daemon 去碰 |
| 讓 helper 管 WARP 的連線狀態(自動 connect / disconnect) | 只在**自己改了設定之後**復原原狀,其他時候 WARP 開不開是使用者的事 |

## 驗收

WARP 連線、`OFFICE 2` 連線、跳板 `smart`、Tailscale `Running` 的狀態下:

1. `ping 192.168.50.102` 通,`route -n get 198.51.100.20` 回實體介面。
2. `https://www.cloudflare.com/cdn-cgi/trace` 回 `warp=on`。
3. `warp-cli tunnel ip list` 含跳板主機與所有 WireGuard 端點,且**不含**
   `192.200.0.0/24`、`199.165.136.0/24`。
4. `warp-excludes.txt` 只列 helper 加的項目;刪掉一條 VPN 設定後一分鐘內對應排除被移除。
5. 關掉 Wi-Fi、只留 WireGuard 隧道,helper log 不再出現「第 N/5 次」,也不重啟。
6. `tailscale status` 是 `Running`,`verify-split.sh` 全綠。

## 未驗證的風險

- root 的 `scutil --nc list` 看不看得到使用者的 VPN 設定(見「環境事實」)。
- WireGuard App 若在隧道連線中重新解析主機名端點而得到不同 IP,排除清單會落後一輪(最多一分鐘)。
- `warp-cli` 由 root 執行是否與使用者的註冊共用同一份設定。消費者版的註冊在 `warp-svc`(系統 daemon)那邊,預期共用;裝好第一次自檢的 log 會給出答案。
