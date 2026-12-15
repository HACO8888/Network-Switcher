# 多條 WireGuard、WARP 感知的跳板判斷、逐目標自動繞道

2026-12-15

> 位址一律是文件用的範例值(RFC 5737)。實際的跳板主機與 WireGuard 端點
> 在 `config.sh` 與各 VPN 設定裡,不進版控。

## 目標

1. **WARP、Tailscale、多條 WireGuard 同時開著時各自都能用**,DERP 每個區域都連得上。
2. **WireGuard 可以同時開兩條以上**。
3. **自動找出這個網路擋掉的目的地(網域、IP、服務、埠)**,替每一個挑一條通的路:
   直連、WARP、或跳板。

## 起因:2026-12-15 的實測矩陣

在家用線路(閘道 `192.168.20.1`)上,Tailscale(`--accept-routes --shields-up`)開著,
逐一連每條 VPN 設定量測:

| 組合 | 結果 |
|---|---|
| Tailscale + 任一條 WireGuard(單獨) | 兩邊都通,MagicDNS 正常 |
| 兩條 WireGuard(官方 App)同時 | **後連的那條是黑洞**,而且它的 DNS 會變成系統預設 |
| SITE1 MGMT / defguard site1-mgmt + Tailscale | `10.20.0.0/24`、`10.20.1.0/30` **兩邊宣告同一段**,Tailscale 勝出 |
| WARP 開 + Tailscale | `netcheck` UDP: false、Nearest DERP: unknown;**跳板沒有開** |
| WARP 關 | 部分 DERP 區(sfo、den)時好時壞 |

### 1. 官方 WireGuard App 一次只能跑一條

整台機器只有一個 `WireGuardNetworkExtension` 行程。用 `scutil --nc start` 或系統設定
再開第二條時,系統替它建了新的 utun,wireguard-go 卻抓到第一條的 utun:

```
Created a new NEVirtualInterface "utun11" from socket
Starting tunnel from the OS directly, rather than the app
Tunnel interface is utun15          ← 是第一條的
```

第二條的路由與 DNS 掛在一個沒人讀的 utun 上。`scutil --nc list` 兩條都顯示 Connected。
實際症狀:`utun` 收包數 0、目的地 100% 掉包,**而且它的 DNS(例:`10.13.0.1`)
成為 resolver #1,所有一般網域查詢逾時** —— 使用者看到的是「DNS 壞掉」。

這是 App 的架構限制,不是 Tailscale 造成的,也修不到 App 裡面。

### 2. 跳板判斷沒有把 WARP 算進去

網路清單(`relay-networks.txt`)以「閘道|閘道 MAC」為鍵。WARP 一連上:

- tailscaled 走實體介面,WARP 的防漏把實體介面上所有沒排除的目的地丟掉 ——
  DERP/STUN 全滅(2026-09-04 已實測過一次);
- 但閘道與 MAC 都沒變,`RelayAuto.evaluate` 認為「網路沒換、判斷還新、現況符合」,
  直接返回,跳板永遠不會開。

同一個實體網路,WARP 開與關的答案**正好相反**,卻被記成同一筆。

### 3. 路由重疊

`gw-mgmt-site1`(tailnet 的 subnet router)與 SITE1 MGMT 的 AllowedIPs 完全相同。
兩條都通時沒差;任一邊的資料平面死掉(WARP、被擋的網路),`10.20.x` 會被導進死掉的那一邊。

## 硬限制(沿用,不可違反)

- **同一個 IPv4 目的地不能同時在 WARP 排除清單與跳板路由上。** WARP 的 `add-range`
  是切路由實作的,會蓋掉 sshuttle 的 pf 重導(`WARP.swift` 檔頭第 1 條)。
  所以每個目的地只能三選一:**直連**(WARP 開著時 = 加進 WARP 排除)、
  **WARP**(什麼都不做)、**跳板**(加進 sshuttle 路由)。
- WARP 自己的解析器永遠不排除、不導進跳板。
- 探測「這個網路擋不擋」一律綁實體介面;對照組走預設路由。
- 讀不到 / 量不到的時候不動。

## 階段一:WARP 感知的網路判斷(修 bug)

`RelayAuto.Identity` 加上 WARP 連線狀態,鍵變成 `閘道|MAC|warp`(WARP 連著時)。
WARP 開與關各自有一筆判斷,互不覆蓋;WARP 切換等於換網路,下一輪自檢(≤60 秒)
就會套用清單或重新偵測。

- WARP 狀態讀 `warp-cli status`,快取 15 秒(`status()` 每 10 秒會經過 `currentVerdict()`)。
- **讀不到就沿用上一次讀到的值**,從沒讀到過視為關。不能把「讀不到」當成「換了網路」——
  那會讓每一輪都停跳板重測。
- 舊的、沒有 `|warp` 的清單項目照樣是 WARP 關時的判斷,不用遷移。

WARP 開著時的偵測結果天然就是「被擋」(DERP 探測綁實體介面會被防漏丟掉),
於是開智慧跳板、補 DERP 路由 —— 這條路 2026-09-04 實測可用(pong via DERP 75 ms)。

## 階段二:helper 管理的 WireGuard(多條同時)

不經官方 App,helper 以 root 直接跑 `wireguard-go` + `wg`(`brew install wireguard-tools wireguard-go`)。
每條隧道一個行程、一個 utun,條數不受限。

### 設定檔

- 放在 `/Library/Application Support/Network Switcher/wireguard/<名稱>.conf`,root 600。
- 匯入:選單列 App 選一個從 WireGuard App 匯出的 `.conf`(或 zip 解出來的),
  經 socket 交給 helper 寫入。私鑰只經過本機 unix socket(admin 群組才連得上)。
- 介面名稱由 helper 產生,不用設定檔名(`OFFICE 2` 這種帶空白的名字不合法)。

### 啟動(不用 wg-quick)

wg-quick 在 macOS 會用 `networksetup` 改**每一個**網路服務的 DNS,直接跟 DNS 模式打架;
它加路由遇到同一段已存在會整個失敗。所以 helper 自己做 wg-quick 的那幾步:

1. `wireguard-go utun`(`WG_TUN_NAME_FILE` 拿到實際的 utunN)
2. `wg setconf utunN <只含 wg 認得的欄位>`
3. `ifconfig utunN inet <Address> <Address> alias`、MTU
4. AllowedIPs 逐條加路由(見下一節)。`0.0.0.0/0` 用 `0/1` + `128/1`,並為端點加一條走實體閘道的 /32。

### DNS:預設不碰

設定檔的 `DNS =` **不會**變成系統預設解析器 —— 那正是「死掉的隧道把全機 DNS 拖下水」的來源。
需要內部名稱的話,在設定檔加註解 `# Domains = corp.example`,helper 為每個網域寫
`/etc/resolver/<網域>` 指向該 DNS,隧道下線時移除。

### 路由重疊:挑活著的那條

加路由前比對現有路由表。某段 AllowedIPs 已經有別的介面(Tailscale、另一條 WG)宣告時:

- 探測目標:設定檔的 `# Probe = <IP>`;沒有的話用落在該段裡的 DNS 位址;再沒有就用該段第一個主機位址。
- 用 `ping -b <介面>` 分別從兩個介面量。
- **WG 通、對方不通**,或兩邊都通但 WG 快 → 加兩條**更長的前綴**(`/24` → 兩條 `/25`)壓過對方。
- **對方通、WG 不通** → 不加(或撤掉),讓對方承擔。
- 都不通 → 不動,保留現狀。
- 每分鐘自檢重量一次;只在結論改變時動路由。

### 跟其他東西的關係

- **WARP**:helper 管理的隧道端點併進 `VPNEndpoints`,照現有的調和流程加進排除清單。
- **官方 App**:同一把金鑰不能兩邊同時連(對端會在兩個位置之間跳)。
  啟動前若 `scutil` 顯示有端點相同的設定是 Connected,拒絕並說明。
- **開機**:記住哪些隧道該開著,helper 啟動時帶起來。

## 階段三:逐目標自動繞道

把現在的「整個網路擋不擋 Tailscale → 全部 DERP 走跳板」推廣成「每個目的地各自挑路」。

### 目標

- 網域(可帶埠):`example.com`、`example.com:8443`
- IP / CIDR(可帶埠):`192.0.2.7`、`192.0.2.0/28:22`
- 服務預設集:`tailscale`(控制平面四個主機 + derp-map 上所有節點,埠 443)
- 被動學到的(下一節)

### 量測

| 路徑 | 方法 | 什麼時候能量 |
|---|---|---|
| 直連 | 綁實體介面;443/HTTPS 用 curl 完成 TLS,其他埠用 TCP connect | WARP 關,或該目的地已在 WARP 排除上 |
| WARP | 走預設路由 | WARP 開 |
| 跳板 | 在跳板主機上跑同樣的探測(`ssh <跳板> curl/nc`) | 跳板主機連得上 |

WARP 開著時,沒排除的目的地從實體介面一定不通(防漏) —— 那不是「網路擋」,
所以直連的結果**沿用同一個實體網路在 WARP 關時量到的**;沒量過就不考慮直連。

### 選路

- 一般目的地:WARP 開 → WARP、直連、跳板;WARP 關 → 直連、跳板。取第一個通的。
  WARP 開時不為了「直連也通」去加排除 —— 使用者開 WARP 就是要它當出口。
- 會繞過 WARP 的流量(tailscaled 的 DERP/STUN):直連、跳板。直連通就加進 WARP 排除,
  於是 WARP 開著時 DERP 也是直連、STUN 也通(UDP: true)。
- 結果依「實體網路(閘道|MAC)」記住,24 小時重測;換網路時重測全部。
- 已經走跳板的目的地要重測直連必須先停跳板(pf 重導會攔下綁介面的探測),
  所以只在換網路或 24 小時到期時做,不在每分鐘的自檢裡做。

### 被動偵測

helper 在實體介面上跑 `tcpdump`,收兩種訊號:

- 遠端在握手階段送 RST(對 ClientHello 回 reset 是 SNI 過濾的典型樣子);
- SYN 重送三次都沒有 SYN-ACK。

訊號只是**候選**:進佇列,經上面的主動量測確認「直連不通、另一條路通」才改路由。
私有網段、tailnet、跳板主機、WARP 自己的位址一律忽略;每個位址 30 分鐘內最多確認一次,
每分鐘最多確認 20 個,避免被一般的連線關閉洗版。

### 落地

- 跳板路由:新增 `bypass-routes.txt`,併進 `Relay.routes()`,類別顯示為 `auto`;
  集合有變才重開 sshuttle,一輪最多重開一次。
- WARP 排除:選「直連」的目的地併進 `WARP.desired()`,照既有的調和與記帳流程。
- `RelayAuto` 的網路層判斷保留為「這個網路需要跳板嗎」的捷徑:
  有任何目的地選了跳板就開智慧模式,沒有就關。

## 不做的事

- 不改官方 WireGuard App 或 defguard 的設定。
- 不用 NetworkExtension 看所有流量(需要另外簽章的系統擴充功能)。
- 不按埠排除 WARP(消費者版做不到)。

## 驗證

- `scripts/test-helper.sh`:Identity 鍵、WG 設定解析、重疊判斷的前綴切割、選路真值表。
- 實機:`scripts/verify-split.sh` 加上
  - WARP 開 → 60 秒內跳板開啟、`tailscale netcheck` 有 DERP 延遲;
  - 兩條 helper 管理的 WG 同時通;
  - `10.20.x` 在 Tailscale 停掉時改走 WG。

## 實作時的修正(實測推翻了原設計)

1. **WARP 開著時跳板完全無效。** 原本階段一的「WARP 開著 → 判定被擋 → 開跳板」是照 2026-09-04
   的實測寫的;這次(WARP 2026.9、MASQUE、Daemon 模式)量到:
   - 綁實體介面、目的地沒排除 → WARP 在 socket 層直接拒絕(`Connection refused`,1 ms),封包沒產生;
   - 不綁介面 → 走 WARP 的 utun,sshuttle 的 pf 重導接不到(connect 300 ms,本機接手應該 0 ms);
   - 重開 sshuttle 也一樣。WARP 關著時同一條路由 connect 0.2 ms,跳板本身沒問題。

   所以 DERP 改成**一律加進 WARP 排除**(IPv4 + IPv6,約 186 條,derp-map 讀不到時用快取),
   不受「跟跳板路由重疊就不加」的限制。WARP 開著時 Tailscale 因此是直連 DERP:
   UDP: true、27 區 93 節點 279/279。階段一的 `|warp` 鍵保留 —— 排除之後 WARP 開著的判斷是 open,
   跳板關掉,這正是對的。
2. **自動繞道在 WARP 開著時不選跳板**,只在 WARP 與直連(排除)之間挑。WARP 不通、直連沒量過時
   先排除再實測(排除之後綁介面量得到了);實測直連也不通就撤回排除。
3. **網域目標用 WARP 的網域排除,不用 IP。** Gmail 的 MX 前後兩次解析給 `.26` 與 `.27`,
   排除的是上一次的位址,連的是這一次的 —— 時通時不通。
4. **被動偵測在 WARP 開著時停用。** 實測一開 WARP,它就把 `8.8.8.8`、`1.1.1.1` 這些
   「SYN 一再沒有回應」的 DNS 伺服器導進跳板 —— 那是 WARP 的防漏,不是網路擋。
   載入狀態時一併清掉「只在 WARP 開著時學到的」被動紀錄。
5. **WARP 狀態快取在網路變更時作廢。** WARP 連上 2 秒後的判斷讀到快取的「關」,
   自動繞道以為什麼都沒變;另外 `Bypass.tick()` 只要識別(含 WARP)跟上一輪不同就立刻重測。
6. **被跳板攔截而量不到直連的目標,沿用舊判斷。** 原本會用「直連沒量到」重新選路,把 DERP 判成跳板。

## 實機驗證結果(2026-12-15)

| 項目 | 結果 |
|---|---|
| WARP 開 + Tailscale | Health 無警告、UDP: true、DERP 93/93 |
| 三條 helper WireGuard + WARP + Tailscale 同時 | OFFICE 2、SITE1 都通;SITE2 從未握手(伺服器端,官方 App 也無法證明是通的) |
| `10.20` 重疊 | Tailscale 關 → WG 用 /24;開回 → WG 用兩條 /25 壓過;兩種都通 |
| 同金鑰防呆 | 官方 App 連著 OFFICE 2 時 helper 拒絕 |
| 逐目標:WARP 擋 25 埠、直連通 | 自動判定直連、照網域排除,WARP 開著連得上 |
| 逐目標:刪除監看目標 | 對應的 WARP 排除自動移除 |
| 階段一:WARP 連上 | 8 秒內重新判斷(網路變更事件) |

沒有實機驗到的:「WARP 關、直連被擋 → 跳板」—— 家用線路找不到穩定被擋的目標;
真值表與落地路徑有單元測試,WARP 關時跳板本身的導流有實測(connect 0.2 ms)。
