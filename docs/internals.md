# 設計筆記

這份是「為什麼長這樣」:每個設計決定的依據、踩過的坑、壞掉時會是什麼樣子。
只是要安裝使用的話,看 [README](../README.md) 就夠了。

> 位址與網域都是文件用的範例值([RFC 5737](https://www.rfc-editor.org/rfc/rfc5737)),實際部署填在 `config.sh`。

## 這個網路擋了什麼

以下是在校園網路上實測的結果。**這些數字是每一個設計決定的依據** ——
沒有它們,底下那些看起來多餘的防護都會像是過度工程。

| Port | 可用 | 說明 |
|---|---|---|
| 53 | 僅校內網段 | 只有校內 resolver 通得過 |
| 853 | ❌ | DoT 標準埠被明確封鎖 |
| 5353 | ❌ | |
| 52 / 80 / 443 / 8443 | ✅ | |

但**光是走 443 還不夠** —— 還有一層 SNI 過濾:

```
$ curl https://cloudflare-dns.com/dns-query
* Connected to cloudflare-dns.com (1.1.1.1) port 443
* TLS handshake, Client hello (1):
* Recv failure: Connection reset by peer
```

TCP 連得上、DNS 也解得到,但 TLS Client Hello 一帶上已知 DoH 供應商的名字就被切斷。

| 供應商 | 結果 |
|---|---|
| cloudflare-dns.com · dns.google · quad9 · mullvad · opendns · nextdns · twnic | ❌ TLS 被 reset |
| dns.adguard-dns.com · doh.sb | ✅ 還沒被列入 |
| **dns.example.com** | ✅ 私人網域,不在名單上 |

完整的封鎖實測(埠、SNI、DNS 沉洞三種手法逐一分辨)見 [docs/campus-blocking.md](campus-blocking.md);所有要處理的位址(Tailscale 控制平面、88 個 DERP 節點、Cloudflare 端點)整理在 [docs/endpoints.md](endpoints.md),可用 `./scripts/dump-endpoints.sh` 重新產生。

結論:**只有自架網域可靠**。所以「牆外的世界」也得經由自己的伺服器中繼 ——
路上看到的永遠只有 `dns.example.com`,伺服器替你去問公開解析器。

## 兩個模式

| 模式 | DNS | 用途 |
|---|---|---|
| 🛰️ 牆外的世界 | 127.0.0.2 → `dns.example.com/world-query` | 中繼到公開解析器,不經本機過濾 |
| 🔄 原始狀態 | DHCP | 還原 |

原本還有「校內解析器」與「挖地道」(127.0.0.1 → 自架 AdGuard 過濾)兩個模式,已經移除 —— 沒在用的模式意味著一支沒人指向的常駐轉發器,和選單上兩格永遠不會被按的東西。`install.sh` 會順手卸掉舊的 `doh-haco` daemon,helper 啟動時也會把記著的舊模式改記成「原始狀態」。

## 跳板

封鎖不只針對 DNS —— Tailscale 的控制平面與 DERP 也被擋。但 **22 埠沒擋**,所以用 `sshuttle` 透過自己的伺服器透明重導,兩層封鎖都繞得過。

| 設定 | 行為 |
|---|---|
| **自動**(預設) | 偵測這個網路擋不擋 Tailscale,擋就開智慧、不擋就關掉 |
| 關閉 | 全部直連 |
| 智慧 | 只有路由表上的目的地走跳板,其餘直連 |
| 全部 | 所有 TCP 走跳板 |

路由表三個來源:種子清單、DERP 節點(跟 `tailscale debug derp-map` 要)、探測器自動學到的。選單的「路由與網域…」開一個視窗管理這些 —— 內建與 DERP 標成不可刪,因為它們由程式維護,刪了下一輪就會被加回來。**讓人按一個註定失效的刪除鈕比不給他按更糟**:東西消失了、過一分鐘又出現,而畫面上沒有任何東西解釋為什麼。

### 跳板會自己死,所以要有人看著

sshuttle 的 SSH 一斷它就結束 —— 換網路、睡醒、伺服器打個嗝都會。而 `status()` 回報的模式是從行程算出來的:

```swift
"relayMode": active ? current.rawValue : RelayMode.off.rawValue,
```

所以行程沒了的時候,選單顯示的是「關閉」,看起來像設定自己跑掉。實際上 `relay-mode.txt` 還寫著 `smart`,只是沒人把它重新開起來 —— `restoreSavedMode()` 只在 helper 啟動時跑一次。

三層保護,由快到慢:

| 情況 | 怎麼發現 | 多快補回來 |
|---|---|---|
| sshuttle 結束 | 核心通知(process source) | 馬上,失敗再隔 3、6、9 秒重試 |
| 換了網路,SSH 的本機位址已經不在 | 網路變更時比對 | 約 2 秒 |
| 以上都沒接住 | 每分鐘自檢 | 一分鐘內 |

第二種最容易漏:sshuttle 會抱著一條死掉的 SSH 活到 ServerAlive 逾時,行程還在、照樣接手流量,
看起來是「連得上但卡住」。只看行程在不在是看不出來的。

### 只用一條 SSH

開跳板前的試連、sshuttle、遠端量測共用一條連線(`ControlMaster`)。主機常有連線次數限制 ——
`server/harden.sh` 自己就設了 30 秒六次 —— 不共用的話,換網路時連試幾次就被自己的主機擋掉。
共用的那條會記住是從哪個本機位址連出去的,位址不在了就收掉重連。

### 改路由不會斷線

sshuttle 只在啟動時讀一次路由。原本每改一條就整個重開,等於把所有經跳板的連線全部砍斷 ——
光是被動偵測,2026-12-15 到 12-23 就觸發了將近一百次。

現在只換它寫在 pf 裡的規則(`pfctl -a sshuttle-<埠> -f …`,原子替換)。已經建立的連線靠 state 走,
不受影響;實測同一條 TLS 連線跨過加路由、刪路由都還在用。重新偵測時要「暫時不經跳板」也是同一招。
換不成才退回重開。

helper 自己重啟(升級、當掉)時會**接手**還活著的 sshuttle,不再先砍掉重練。

### 自動判斷怎麼運作

不是綁 SSID —— 校網跟家用線路都會擋,但兩者的 SSID 與閘道完全不同,綁清單等於每換一個環境就要手動加一筆,而且學校哪天解除封鎖也不會自己關掉。

偵測方式是對 `controlplane.tailscale.com` 發一次請求,同時對 `cloudflare.com` 發一次當對照組。**對照組也失敗就是根本沒網路,不是被擋** —— 這兩件事分不開的話,拔掉網路線就會被誤判成「這個網路會擋」而把跳板打開。

判斷結果會連同閘道 MAC 記進 `relay-networks.txt`,下次連到同一個網路直接套用,不必再等偵測。記錄有時間戳,**超過一天會重測**:沒有這條的話清單就是不可推翻的,被記成「會擋」的網路永遠不會再被檢查。

偵測時要**暫停**導流。開著的時候控制平面本來就走跳板,一定測得通 —— 那量到的是跳板活著,不是網路沒擋。暫停只影響新連線,已經在跳板上的不會斷(見上一節)。

沒見過的閘道位址,但**同一台閘道設備**(同一個 MAC)在別的網段被記成「會擋」的話,先照著開。校網每棟樓的閘道位址都不同、設備是同一台,不必每換一間教室就重測一次。只借「會擋」,不借「沒擋」。

**探測要綁實體介面,對照組不能綁。** 兩個檢查問的是不同的問題:

| 檢查 | 問題 | 走哪條路 |
|---|---|---|
| 對照組 `cloudflare.com` | 這台有沒有網路 | 預設路由(經 WARP 或直連都算) |
| 探測 `controlplane.tailscale.com` | **tailscaled 那條路**被擋了嗎 | 綁實體介面 |

`tailscaled` 會刻意繞過其他 VPN 隧道直接走實體介面,而 `curl` 預設走預設路由 —— WARP 連著的時候那是 utun。用預設路由去量,在「WARP 通、實體被擋」的環境會量到「沒被擋」,於是把跳板關掉,而 tailscaled 走的那條路其實還是死的。實測就是這樣:WARP 一上線,自動判斷關掉跳板,Tailscale 隨即從 `Running` 掉成 `Stopped`。

反過來,對照組**也**綁實體介面則會全面失效:WARP 連線時會擋掉實體介面上不在排除清單裡的流量,對照組必定失敗,自動判斷永遠停在「沒有網路」而什麼都不做。

**控制平面通了還要再問一次 DERP。** WARP 連線時控制平面在它的排除清單上,實體介面出得去、探測回 200,
自動判斷於是記成「沒有擋」把跳板關掉 —— 但 DERP 節點沒有一個被排除,tailscaled 從實體介面送出的
DERP 與 STUN 全被 WARP 的防漏擋掉,`netcheck` 回 `UDP: false`、`Nearest DERP: unknown`,選單跳
「Relay Server Unavailable / no-derp-connection」。WARP 一斷同一台立刻正常。所以探測分兩題:
控制平面通不通、DERP(兩個不同區域的節點,任一回應即可)從實體介面出不出得去;任一題不通就開跳板。
只放一個 DERP 節點會被那個節點自己的故障誤導 —— 2026-09-04 檀香山整區從跳板主機與 WARP 都連不到,
那是上游的問題,Tailscale 只會對那一區警告,別的區域照常。

### 逐目標自動繞道

上面的判斷只回答一個問題:「這個網路擋不擋 Tailscale」。但網路擋的常常是一部分 ——
選單「路由與網域…」的**監看目標**(`example.com`、`example.com:8443`、`192.0.2.7:22`)會逐一判斷:

| | WARP 關 | WARP 開 |
|---|---|---|
| 第一選擇 | 直連 | WARP |
| 不通時 | 跳板(加一條「自動」路由) | 直連(網域照名字、IP 照位址加進 WARP 排除) |
| 都不通 | 維持原狀 | 維持原狀 |

結果依實體網路(閘道|MAC)記,24 小時重測,換網路或 WARP 開關時立刻重測。
介面上刪掉一條「自動」路由,那個位址 24 小時內不會再被加回來;要整批重來按「清除自動學到的」。
正在繞的網域每十分鐘重新解析一次,新位址會併進路由。

**被動偵測**:WARP 關著時,helper 在實體介面上跑 `tcpdump`(只收 SYN、FIN 與 RST),
同一個目的地「握手階段被 reset」「連線被拒」累積三條連線,或「SYN 連送三次沒回應」,
而且跳板連得到,就把它導進跳板,一天後過期重來。

「握手階段」是用**序號**認的:同一條連線、我們沒有先關、RST 的序號正好是 SYN-ACK 的下一個 ——
也就是對方一個位元組都還沒送。原本只看「SYN 之後三秒內有沒有 RST」,不分是哪一條連線,
於是伺服器收掉閒置舊連線的 RST 全被算進去,Apple、Google、Microsoft 六十幾個位址
就這樣被導進 SSH 隧道,而且永遠不過期。

私有網段、tailnet、跳板主機、DERP、VPN 端點一律不理。
**WARP 開著時整個停掉** —— 那時實體介面上的失敗是 WARP 自己的防漏造成的,
實測一開 WARP 就把 `8.8.8.8`、`1.1.1.1` 誤判成被擋。

**WARP 開著時不會選跳板**:2026-12-15 實測(WARP 2026.9、MASQUE、Daemon 模式),
WARP 連著時 sshuttle 的 pf 重導完全失效 —— 綁不綁介面、重開 sshuttle 都一樣,
連線照樣直接出去(connect 300 ms,本機接手應該是 0 ms)。要經跳板的東西,只能在 WARP 關著時。

### 不要把 WARP 的解析器導進跳板

症狀是 WARP 一直連不上,狀態列在 `Connecting` 與 `Unable — Connectivity check failed due to DNS Lookup Failed` 之間跳。

原因:WARP 的 DoH 解析器就是 `cloudflare-dns.com`。而如果你曾經把它加進監看清單,探測器會學到它的 A 記錄(`104.16.248.249`、`104.16.249.249`)並寫進路由 —— 於是 **WARP 的 DNS 查詢被導進 SSH 隧道**,連線檢查就過不了。

```sh
# 從選單「路由與網域…」刪掉,或
printf 'route-del 104.16.248.249/32\n' | nc -U /var/run/tw.haco.networkswitcher.sock
printf 'watch-del cloudflare-dns.com\n'  | nc -U /var/run/tw.haco.networkswitcher.sock
```

清掉之後 WARP 十秒內就連上。**監看清單不要放 WARP 自己要用的東西。**

### pf anchor 會累積

`stop()` 只清 anchor 裡的規則、不移除 anchor 本身,所以每次換重導埠就多一個:

```
$ sudo pfctl -s Anchors
  com.apple
  com.cloudflare.warp_svc
  sshuttle-12297 / -12298 / -12299 / -12300     ← 只有一個 sshuttle 在跑
```

**helper 現在會自動修這件事。** 開跳板之後與每分鐘的自檢都會問一次「流量真的有進來嗎」:
開一條連線到一定會被導的位址,看系統連線表上有沒有出現 `127.0.0.1.<重導埠> ← 我們這條連線`。
沒有的話就重開一次,前後都寫 log。

原本看的是「被擋的網站通不通」。在沒被擋的網路上直連也會通,所以重導壞了量不出來:
2026-12-23 就這樣,跳板開著、面板也說開著,流量其實全部直連。WARP 開著時不檢查 —— 那時重導本來就無效。

真正的成因是**規則順序**。pf 預設是最後一條符合的算數,而 macOS 的網路共享(OrbStack 之類的虛擬機會用到)
把自己的 anchor 掛在最後面,裡面的 `pass` 蓋掉了 sshuttle 的 `route-to lo0`。所以開好之後會把規則換成帶
`quick` 的版本(`Relay.pfRules`),符合就定案。

**不要用 `pfctl -f /etc/pf.conf` 重建主規則。** 它確實會讓跳板恢復,但那是因為把排在後面的東西全清掉了 ——
包括網路共享的 NAT,虛擬機可能因此斷網。`pfctl -F all` 更糟,到下次開機前防火牆都是空的。

### Tailscale

控制平面在 `192.200.0.0/24`、logging 在 `199.165.136.0/24`,兩段都是種子路由。而且被擋的**不只校網**,家用線路上一樣:

```
$ tailscale up
read tcp 192.168.1.101:63218->192.200.0.111:443: read: connection reset by peer
```

開了跳板同一台機器立刻 `Running`。所以這兩段是常態需要的種子,不是校內限定。

**但登入成功不等於能用。** 只導控制平面的話,Tailscale 會卡在這裡:

```
Relay Server Unavailable — code: no-derp-connection, DERP Region: Hong Kong
```

DERP 是資料平面的中繼,走 TCP 443 連 `derpNN?.tailscale.com` —— 同樣被切。而且**擋的是名字不是位址**,同一個 IP 換個 SNI 就連得到:

```
SNI=derp20c.tailscale.com  → 握手中途被切斷
SNI=example.com            → 走到伺服器才回 TLS alert 80(憑證不符)= 連線活著
```

香港與東京都一樣,不是單一節點的問題。這些節點散在 28 個區域、47 個不相鄰的 `/24`,沒辦法用一兩條種子涵蓋,所以直接跟 `tailscale debug derp-map` 要 —— 88 個節點全部收進路由,不是只收「目前用到的區域」:peer 換國家就會換 region,只收現在用到的會在對方移動時安靜失效,症狀是某一台突然連不上而其他台都好。

有先後關係:derp-map 要跟控制平面拿,而控制平面得先通。所以是「種子讓控制平面通 → 跳板起來之後才補得到 DERP」,不是一次到位。

至於 UDP,`netcheck` 回報 `UDP: true`,peer 之間打得出直連(實測 `via 203.0.113.11:41641 in 6ms`),所以 DERP 只在握手階段吃重,不會拖慢實際流量。

```
$ tailscale status
100.64.0.11    my-macbook
100.64.0.44     apps-1
...
```

### 跟 Cloudflare WARP 共存

WARP 當預設出口;跳板主機、每一條 WireGuard 的端點、Tailscale 的控制平面與所有 DERP 節點直連。
要動的都在 WARP 那邊的排除清單。

> WARP 開著時跳板(sshuttle)沒有作用,見「逐目標自動繞道」最後一段。
> 所以 WARP 開著的時候,被擋的網路上要靠跳板的東西都不會通 —— 要用跳板就把 WARP 關掉。

**消費者版(`warp-cli registration show` → `Account type: Free`)由 helper 自動維護**,不必手動設:

| helper 會加的 | 從哪來 |
|---|---|
| 每一條 VPN 設定的端點 `/32`(IPv6 端點是 `/128`) | `scutil --nc show <名稱>` 的 `RemoteAddress`。新增一條 WireGuard 設定,一分鐘內就被排除 |
| 跳板主機 `/32` | `config.sh` |
| `fd7a:115c:a1e0::/48`、`2606:B740:49::/48`、`2606:B740:1::/48` | Tailscale 的 IPv6 段 |
| `controlplane` · `login` · `log` · `api` `.tailscale.com` | 網域排除 |
| `ts.net` | Local Domain Fallback(消費者版只登記網域;解析落到系統解析器,由 Tailscale 自己的 `100.100.100.100` 回答) |
| derp-map 上每個節點的 IPv4 `/32` 與 IPv6 `/128`(約 186 條) | `tailscale debug derp-map`;讀不到時用上次存的 `derp-nodes.txt` |
| helper 管理的 WireGuard 端點 | 設定檔的 `Endpoint` |
| 自動繞道判定「WARP 開著時直連」的目標 | 網域用網域排除、IP 用 `/32` |

**為什麼 DERP 非排除不可:** tailscaled 綁實體介面連 DERP,而 WARP 對綁實體介面、目的地又沒排除的連線
是在 socket 層直接拒絕(`connect ... Connection refused`,1 ms)—— 封包根本沒產生,跳板也接不到。
排除之前:`netcheck` UDP: false、Nearest DERP: unknown、Health「could not connect to the relay server」;
排除之後:UDP: true,27 區 93 個節點各探測三次 279/279 通。DERP 的排除**不受**「跟跳板路由重疊就不加」那條限制 ——
WARP 關著時排除清單不起作用,跳板照常導;WARP 開著時跳板本來就救不了 DERP。

只動自己加的:helper 加過的項目記在 `/Library/Application Support/Network Switcher/warp-excludes.txt`,
移除時只移除記過、而且已經不需要的。WARP 預設的 RFC1918、`100.64.0.0/10` 與你自己加的東西一律不碰 ——
但有個例外:你手動加的項目若剛好就是 helper 想要的那一條,它會被「採用」進記帳(否則原本就存在的排除永遠管不到),
日後那條不再需要時,helper 就會連同自己加的一起移除。不想被動到的,別跟表上的項目重複。
改完設定 WARP 有時會斷線(`Reason: Settings Changed`),有時不會 —— helper 記下改前的狀態,原本連著就重連。

**為什麼端點非排除不可:** WARP 一連上,`route -n get <WireGuard 端點>` 就回 WARP 的 utun,
隧道被包在 WARP 裡,實測 100% 掉包;端點以 `/32` 排除之後路由回到實體介面,隧道立刻恢復,一般流量仍走 WARP。
跟「跳板主機必須排除,否則 SSH 被包進 WARP」是同一件事。Surfshark 的端點是 `Multiple endpoints`,拿不到,不處理。

**Team 版(Zero Trust)** 本機一律回 `Invalid account type`,helper 會在 log 提示一次然後跳過;
下面那張表得在後台的 Device settings 手動設。

**Split Tunnels → Exclude(IP)**

| 位址 | 說明 |
|---|---|
| `100.64.0.0/10` | Tailscale CGNAT — 預設清單已經有 |
| `fd7a:115c:a1e0::/48` | Tailscale IPv6 ULA |
| `2606:B740:49::/48` | 控制平面 IPv6 |
| `2606:B740:1::/48` | logging IPv6 |
| `203.0.113.10/32` | **自家跳板主機** |

⚠️ **IPv4 的 `192.200.0.0/24` 與 `199.165.136.0/24` 不要排除。** 那兩段交給 sshuttle 導,
在 WARP 排除反而會壞 —— WARP 的排除是**用路由切割實作**的:把周圍網段包住、
把目標 IP 留在實體介面。實測路由表長這樣:

```
192.200.0/26      utun11      ← .0–.63
192.200.0.96/30   utun11      ← .96–.99
192.200.0.117/32  utun11      ← .101–.116 被刻意跳過,留給實體介面
```

被跳過的那 16 個正是控制平面的 IP,於是它們走實體介面直連、被 SNI 過濾 reset,
而 sshuttle 的 pf 重導又被這組路由蓋過。移除這兩條排除之後控制平面才通。

**原則:同一個網段不要讓 WARP 和 sshuttle 都想接手。** IPv6 那兩條要排除是因為
sshuttle 這邊只送 IPv4 路由,沒人跟它搶。

**Exclude(網域)**(消費者版由 helper 加):`controlplane` · `login` · `log` · `api` `.tailscale.com`

**Local Domain Fallback**(消費者版由 helper 加):`ts.net`(只登記網域,不是指定伺服器 —— 意思是「這個網域不要問 WARP」,解析落回系統解析器,由 Tailscale 自己的 `100.100.100.100` 回答)

三個容易踩的地方:

- `203.0.113.10/32` 不在 Tailscale 官方文件的表上,但必須加。不排除的話 sshuttle 的 SSH 會包在 WARP 裡面,變成隧道套隧道 —— 自家跳板的意義就是不依賴 WARP,結果反而綁死在一起。
- `ts.net` 那條**只設在 WARP 側**。本機不用碰 `/etc/resolver`,Tailscale 起來就自己接管了:

```
resolver #1  search domain[0]: tailnet-example.ts.net  nameserver[0]: 100.100.100.100  if_index: 34 (utun11)
resolver #3  domain: tailnet-example.ts.net.           nameserver[0]: 100.100.100.100
```

自己寫一份 `/etc/resolver/ts.net` 只會跟它打架。

設定完用 `scripts/verify-split.sh` 對一次分流。

### 多條 WireGuard

官方 WireGuard App 一次只能跑一條。整台機器只有一個 NetworkExtension 行程,第二條啟動時
系統替它建了新的 utun,wireguard-go 卻抓到第一條的 —— 第二條的路由與 DNS 掛在沒人讀的 utun 上,
`scutil --nc list` 兩條都顯示 Connected,實際收包數 0;它的 DNS 變成系統預設解析器,
全機查詢逾時。這是 App 的架構,不是 Tailscale 或這個專案造成的。

所以 helper 直接跑 `wireguard-go`(`brew install wireguard-tools wireguard-go`),每條一個行程、一個 utun:

1. 在 WireGuard App 用「Export Tunnels to Zip」匯出。
2. 選單「WireGuard」→「匯入設定檔…」,選那個 zip(或單一 `.conf`)。設定檔存在
   `/Library/Application Support/Network Switcher/wireguard/`(root 600)。
3. 在面板或 WireGuard 視窗打開開關。記住的狀態開機後會自動帶起來。

跟 wg-quick 不同的地方:

- **DNS 不會變成全機預設。** 要解析內部名稱,在設定檔加 `# Domains = corp.example`,
  helper 寫 `/etc/resolver/corp.example` 指向設定檔的 DNS,隧道下線時移除。
- **跟別人宣告同一段時挑活著的那條。** 例如 Tailscale 的 subnet router 與 WireGuard 都宣告 `10.20.0.0/24`:
  helper 綁介面各 ping 一次(`# Probe = 10.20.1.1` 指定目標;沒指定就用落在該段的 DNS,再沒有就用網段 +1),
  WireGuard 活著就加兩條 `/25` 壓過去,死了就撤掉讓 Tailscale 接手。每分鐘重量一次。
- **同一把金鑰不能兩邊同時連。** 官方 App 那條還連著的話,helper 會拒絕並說明。

### 北科 VPN

`Sources/Helper/CampusVPN.swift`,用 `openconnect --protocol=gp`。不用官方 GlobalProtect:它沒有指令列,而且是全隧道。

- **只導校內網段。** 不碰 DNS 與預設路由。VPN 主機自己的位址就在那一段裡,所以連上時要先把它釘到實體閘道,
  不然加密後的封包會被導進自己的隧道。
- **被拒的密碼不送第二次。** 連續錯五次會鎖帳號,而且入口網、信箱、Wi-Fi 是同一組。明確被拒就停到換密碼為止;
  被鎖或要求額外輸入停三十分鐘;只有「密碼還沒送出去」的網路錯誤才自動重試。
- **判讀順序:被鎖 → 被拒 → 要求輸入。** 密碼錯時 openconnect 會連印兩句,先比對後面那句會誤判成「別處正在使用」。
- **密碼不落地。** 鑰匙圈 → socket → 記憶體 → stdin。帳號寫在 root 600 的設定檔,不進指令列。
- **換網路送 SIGUSR2**,用現有的登入 session 重連,不會再送密碼。
- **裝置狀態報告(HIP)照實寫。** openconnect 附的範本不管實際狀況一律回報磁碟已加密;這裡改成當場問系統。

### 三個踩過的雷

**「全部」模式不能真的送 `0/0`** —— sshuttle 不會自動排除私有網段,結果連 `100.64.0.0/10`(Tailscale 的 CGNAT 段)和區網都被導進隧道。跳板主機在公網上,根本連不到這些位址。

症狀極難認:sshuttle 是本機 proxy,TCP **立刻**握手成功,要送資料時才發現對端不可達 —— 看起來是「連上了但卡住」而不是「連不上」,錯誤訊息從 `dial tcp i/o timeout` 變成 `TLS handshake timeout`。實測:

```
100.64.0.44 (tailnet peer)  connect=0.0018s → 0 bytes, timeout
192.168.1.1 (區網閘道)       connect=0.0014s → 0 bytes, timeout
ping 100.64.0.44            正常 (sshuttle 不碰 ICMP)
```

修法是 `all` 模式額外帶 `-x` 排除 loopback / RFC1918 / CGNAT / link-local / multicast / broadcast(見 `Relay.bypassSubnets`)。Tailscale 控制平面在 `192.200.0.0/24` —— 那是**公網**,不是 `192.168/16`,所以排除私有網段不影響登入。

**`pkill -f sshuttle` 會誤殺無關行程** —— 任何命令列剛好含這個字的行程都會中招(終端機裡提到它的指令直接被砍)。改成只收 pidfile 上的 pid。

**pf anchor 名字是 `sshuttle-<重導埠>`,不是 `sshuttle`** —— 硬砍後 anchor 會殘留,繼續把流量重導到一個沒人接的埠,症狀是「關掉了但行為還在」。`stop()` 現在會列舉所有 `sshuttle-*` anchor、反查佔用該埠的行程收乾淨,再清 anchor。

## 架構

```
選單列 App(一般權限)
      │ unix socket /var/run/tw.haco.networkswitcher.sock (0660, group admin)
      ▼
helper daemon(root)
      │ networksetup -setdnsservers
      ▼
系統 DNS ──▶ 127.0.0.2  forwarder ──DoH 443──▶ dns.example.com/world-query (Caddy 中繼→Cloudflare)
```

轉發器常駐,切換只是改 `networksetup` 指向哪個位址 —— 不需要重啟或重設定任何服務。

### 安裝為什麼要一次 sudo

`SMAppService` 可以讓 App 自己註冊特權服務,使用者只要在系統設定按一下允許 ——
但它要求 App 有有效的簽章身分。這個專案先前是 ad-hoc 簽的,所以走 `install.sh`
裝 LaunchDaemon。

簽章與公證後來都到位了(Developer ID、hardened runtime、公證票據),
前提條件已經備齊。**但實測之後決定不遷移。**

用一個丟棄式的測試 bundle 探過:

```
註冊前: notFound
register(): 失敗 — Operation not permitted (SMAppServiceErrorDomain code=1)
註冊後: requiresApproval
```

兩個訊號互相矛盾 —— 系統顯然收下了註冊(狀態變了),但 `register()` 同時報錯。
決定性的證據(daemon 真的被 launchd 拉起來)需要有人在系統設定按下核准,
拿不到那個確認就等於在賭。

而失敗的代價不對稱:

| | `install.sh` | SMAppService |
|---|---|---|
| 成本 | 安裝時一次 `sudo` | 免 sudo |
| 壞掉時 | `launchctl print` 看得到、plist 是純文字、可以手動 bootstrap | 全部進背景項目管理 |

這台機器已經示範過該子系統的靜默拒絕:一個 bundle id 被擋住,任何用它的 App
一啟動就 `exit 0`,沒有 crash log、沒有訊息,最後只能換 id 解決。把 helper、
轉發器、跳板**全部**押進同一個地方,省下的是一次 `sudo`,賭上的是
「壞掉時完全沒有錯誤訊息」——不划算。

執行期行為兩者相同:root daemon 常駐、切換零密碼、App 本身不需要特權。

### root 只執行 root 改得動的檔案

助手是常駐的 root。它執行的任何一個檔案只要使用者帳號改得動,就等於「任何以你身分執行的程式都能拿到 root」。
原本直接跑 `/opt/homebrew/bin/sshuttle` 就是這樣 —— Homebrew 的檔案屬於使用者自己。

| 工具 | 怎麼處理 |
|---|---|
| sshuttle、wireguard-go、wg、openconnect | `protect-tools.sh` 在安裝時複製到 `/usr/local/libexec/networkswitcher-tools`(root 所有) |
| tailscale、warp-cli | 不需要 root,用登入中的使用者身分執行(`runAsUser`) |

兩個不明顯的地方:

- **只搬檔案不夠。** openconnect 用的 p11-kit 會照編進去的路徑回 Homebrew 載入外掛。所以複製之後要把
  執行檔裡的 Homebrew 路徑改掉。檢查方法:`DYLD_PRINT_LIBRARIES=1 <工具> 2>&1 | grep homebrew` 應該是空的。
- **不要加退路。** 受保護的那份不在時就明講缺什麼,不能退回 Homebrew 的,有退路等於沒修。

### 為什麼自己寫轉發器

原本要用 `cloudflared proxy-dns`,但**該功能在 cloudflared 2026.2.0 已被移除**。
`dnsproxy` 不在 Homebrew,`dnscrypt-proxy` 的自訂伺服器要先產生 `sdns://` stamp。

DoH 本質是把原始 DNS 封包 POST 出去再收回來 —— 不需要解析封包內容,
所以 `Sources/Forwarder` 用 Network.framework 寫了一支,UDP + TCP 都支援,零外部相依。

### Bootstrap 死鎖

轉發器啟動時系統 DNS 已經指向它自己,要解析上游主機名就會死鎖。
把上游 IP 釘進 `/etc/hosts` 打斷這個循環。

這件事現在由 **helper 自己維護**(它本來就是 root),不再由 `install.sh` 代勞 ——
啟動時對一次、設定改變時重寫,清空設定會連區塊一起移掉。留一筆指向舊伺服器的
釘選是最難查的那種錯:DNS 看起來有設定、實際上打不通,而錯誤訊息完全不提它。

換伺服器只要改 `config.sh` 再重裝。

轉發器在網路變更時會換一組新的上游連線,查不到就立刻回 `SERVFAIL`,不讓客戶端乾等。
`config.sh` 的 `DOH_FALLBACK`(選填)可以指定備援端點,主要那台沒回應時才用。
「牆外的世界」模式下 helper 每分鐘確認一次轉發器還活著,連兩次沒回應就重啟它,並在面板上說明 ——
**不會**偷偷退回 DHCP 的明文 DNS。

### 判斷「現在走哪個網路」

整支程式最容易壞的一步。原本只有一條路:解析 `networksetup -listnetworkserviceorder`
的文字輸出,拿 `Device: enN)` 反查服務名。它有兩個硬傷:

```
(7) Wi-Fi
(Hardware Port: Wi-Fi, Device: en0)        ← 比對得到
(11) Surfshark. WireGuard
(Hardware Port: com.surfshark…, Device: )  ← VPN 的 Device 是空的,永遠比對不到
```

只要預設路由走 utun,這個比對必定落空,回傳 nil,選單列就卡在問號。
而且整條路徑沒有任何 log —— 壞掉時只看得到一句「找不到目前使用中的網路服務」。

現在改成三層,任一層解得出來就算數,而且每層都寫進 log:

| 層 | 方法 | 為什麼需要 |
|---|---|---|
| 1 | `SCDynamicStore` 讀 `State:/Network/Global/IPv4` 的 `PrimaryService` | 系統自己的判斷,對 VPN / utun 一律有效,不解析文字 |
| 2 | `SCPreferences` 列舉服務,用主要介面的 BSD 名反查 | 動態值讀不到時改讀設定檔 |
| 3 | `networksetup` 文字解析 | 前兩層若因權限或時序失效,這條仍可能通 |

### 壞掉時會自己修

這支 daemon 曾經整整壞了十五小時沒被發現:解析一直失敗,但行程活得好好的,
所以 `KeepAlive` 不會重拉它,而選單列沒開的時候也沒人會呼叫它。

現在有兩道防線:

- **每分鐘自檢**,不依賴 App 有沒有開著。
- **有網路卻連續五次解不出服務就主動退出**,讓 launchd 用乾淨的環境重啟。
  只有自檢會計數(五次 = 五分鐘),中間離線過就歸零;虛擬機的橋接介面不算「有網路」。

「有沒有網路」用 `getifaddrs` 判斷,不用 `route` —— 執行環境壞掉時子行程也會一起失敗,
那會讓程式誤以為「本來就沒網路」而不觸發自癒,正好是原本沉默壞掉的樣子。

### 模式會跟著網路走

設定只寫在「當下的主要服務」上,換網路就會靜默失效:在有線網路選了「牆外的世界」,
隔天改用手機熱點 —— 設定還留在有線那個服務上,Wi-Fi 這邊什麼都沒有,
DNS 悄悄變回 DHCP 給的明文解析器,而圖示照樣顯示牆外。

所以模式會記在 `/Library/Application Support/Network Switcher/dns-mode.txt`,
主要服務一改變就自動套到新的服務上,舊服務上的殘留一併清掉。

**套用前一定先確認解析器真的會回答**,兩種情況都靠它擋下來:

- 轉發器還在暖機(第一次查詢要先建 TLS 連線,實測超過兩秒)

### 出問題時看哪裡

```sh
tail -f /var/log/networkswitcher-helper.log
```

或直接開面板下方的「紀錄」視窗,可以只看問題、搜尋、複製診斷資訊(含目前狀態,貼給別人前先看一眼)。

| 選單列圖示 | 意思 |
|---|---|
| 直行 / 岔路 / 轉彎 | 跳板關閉 / 智慧 / 全部 |
| 驚嘆號 | 有東西壞了:跳板中斷、加密 DNS 沒回應、Tailscale 有警告,或助手連不上(點開看是哪一個) |
| Wi-Fi 斜線 | 沒有網路(助手是好的) |

helper 一直重啟、log 裡卻只有「helper 啟動」時,死因在 launchd 那邊:

```sh
launchctl print system/tw.haco.networkswitcher.helper | grep -E 'runs|last'
```

2026-12-23 查到的 `last terminating signal = Broken pipe: 13` 就是這樣找到的:App 等到逾時先掛斷,
helper 回寫時被 SIGPIPE 結束,八天重啟了 54 次,每次都把跳板一起拖下去。

### 開機自動啟動

四個 LaunchDaemon 都是 `RunAtLoad`,開機就起來。App 本身由 `/Library/LaunchAgents/tw.haco.networkswitcher.app.plist` 在登入時啟動 —— 沒設 `KeepAlive`,選單裡的「結束」才能真的結束。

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
