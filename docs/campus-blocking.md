# 校網封鎖實測

在校內實際量到的封鎖行為。這份是這個專案每一個設計決定的依據 ——
沒有這些數字,底下那些看起來多餘的防護都會像是過度工程。

## 觀測點

```
$ traceroute -n 1.1.1.1
 1  192.168.1.1          ← 自己的閘道
 2  192.0.2.254      ← 校內
 3  192.0.2.14
 4  192.0.2.2
 5  192.0.2.251
```

| 項目 | 值 |
|---|---|
| TCP 對外出口 | `198.51.100.41`(商用線路) |
| UDP 對外出口 | `198.51.100.99`(TANet) |
| 測量時 | WARP 關閉、跳板關閉 —— 兩者都會遮蔽結果 |

**TCP 與 UDP 走不同的上游。** 這條線路依協定分流,所以量出口 IP 要分開量,
只測一種會得到不完整的圖。

## 方法

三種封鎖手法會互相偽裝成對方,所以每一項都要用能分辨的方式量:

| 要分辨 | 方法 | 為什麼 |
|---|---|---|
| 埠被擋 vs 目的地被擋 | 同一個目的 IP(自己的跳板主機)**只變埠** | 目的地固定,差異就只剩埠 |
| SNI 過濾 vs IP 封鎖 | 同一個 IP,**換 SNI** 各握手一次 | 換名字就通,擋的就是名字 |
| DNS 汙染 vs 網路封鎖 | 同一個網域**問不同解析器** | 答案不一樣就是解析層動的手 |

靶機必須確認**真的有人在監聽**。沒監聽的埠會回 RST 或被自己的防火牆丟掉,
兩種都會被誤讀成「校網擋的」。

## 一、埠

同一個目的 IP(自架主機),只變埠。

### TCP

| 埠 | 用途 | 結果 | 手法 |
|---|---|---|---|
| **53** | DNS | ✗ | 靜默丟棄(4 秒逾時) |
| **445** | SMB | ✗ | **主動 RST**(2 ms 回來) |
| **853** | DoT | ✗ | 靜默丟棄 |
| **5353** | mDNS | ✗ | 靜默丟棄 |
| **8080** | HTTP alt | ✗ | 靜默丟棄 |
| 21 · 22 · 23 · 25 · 80 · 110 · 143 · 443 · 465 · 587 · 993 · 995 | 常見服務 | ✓ | |
| 1080 · 1194 · 3128 · 3389 · 4444 · 5222 · 5900 · 8000 · 8443 · 8888 · 9001 · 9050 · 51820 | proxy / VPN / 遠端桌面 / Tor | ✓ | |

兩種手法的差別有意義:**靜默丟棄**要等到逾時才知道失敗(4 秒),
**RST** 是立刻拒絕。前者讓程式看起來像卡住,後者像連線被拒 ——
同樣是「不通」,除錯時看到的症狀完全不同。

`22` 沒擋是這整個專案成立的前提 —— sshuttle 靠它。

### UDP

| 埠 | 用途 | 結果 |
|---|---|---|
| **53** | DNS | ✗ |
| **123** | NTP | ✗ |
| **443** | QUIC / HTTP3 / DoQ | ✗ |
| **5353** | mDNS | ✗ |
| 500 | IKEv2 | ✓ |
| 1194 | OpenVPN | ✓ |
| 2408 | Cloudflare WARP | ✓ |
| 3478 | STUN | ✓ |
| 4500 | IPsec NAT-T | ✓ |
| 51820 | WireGuard | ✓ |

**UDP 443 被擋代表 QUIC 與 HTTP/3 整條不通**,連帶 DoQ 也沒得用。
但 WireGuard、OpenVPN、IKEv2、WARP 的 UDP 埠一個都沒擋 ——
所以校方**不是用埠來擋 VPN 的**。

## 二、SNI 過濾

同一個 IP、兩次握手,一次帶真實 SNI、一次帶 `example.com`。
真的被 reset、假的握得起來 → 擋的是名字不是位址。

| 網域 | 類別 | 真 SNI | 假 SNI | 判定 |
|---|---|---|---|---|
| `cloudflare-dns.com` | DoH | RESET | OK | ★ SNI 過濾 |
| `dns.google` | DoH | RESET | OK | ★ SNI 過濾 |
| `dns.quad9.net` | DoH | RESET | OK | ★ SNI 過濾 |
| `doh.opendns.com` | DoH | RESET | OK | ★ SNI 過濾 |
| `dns.nextdns.io` | DoH | RESET | OK | ★ SNI 過濾 |
| `dns.twnic.tw` | DoH | RESET | OK | ★ SNI 過濾 |
| `mozilla.cloudflare-dns.com` | DoH | RESET | OK | ★ SNI 過濾 |
| `controlplane.tailscale.com` | Tailscale 控制平面 | RESET | ALERT | ★ SNI 過濾 |
| `login.tailscale.com` | Tailscale 登入 | RESET | ALERT | ★ SNI 過濾 |
| `derp20c.tailscale.com` | Tailscale DERP | RESET | ALERT | ★ SNI 過濾 |
| `engage.cloudflareclient.com` | WARP 註冊 | TIMEOUT | OK | ★ SNI 過濾 |
| `dns.adguard-dns.com` | DoH | OK | — | 沒擋 |
| `doh.sb` | DoH | OK | — | 沒擋 |
| `www.wireguard.com` | VPN 官網 | OK | — | 沒擋 |
| `www.google.com` · `www.wikipedia.org` | 對照組 | OK | — | 沒擋 |

黑名單是**逐一列舉**的,不是分類過濾 —— `dns.adguard-dns.com` 與 `doh.sb`
是一樣的東西(公開 DoH),只是還沒被加進去。這也代表**自架網域必然可用**:
它不可能出現在一份人工維護的清單上。

Tailscale 那三筆是這個專案要跳板的直接原因。**DERP 也在名單上** ——
只導控制平面的話會登入成功但資料平面不通,症狀是 `no-derp-connection`。

## 三、DNS 沉洞

同一個網域問不同解析器:

| 解析器 | `nordvpn.com` | `www.torproject.org` | `www.google.com` |
|---|---|---|---|
| `192.0.2.1`(校內) | **1.1.1.5** | **1.1.1.5** | 正常 |
| 自己的閘道(轉發到校內) | **1.1.1.5** | **1.1.1.5** | 正常 |
| `8.8.8.8` / `1.1.1.1` / `9.9.9.9` / `168.95.1.1` | 逾時 | 逾時 | 逾時 |
| 自架 DoH(`127.0.0.2`) | `104.16.208.203` | `95.216.163.36` | 正常 |

被沉洞到 `1.1.1.5` 的(該位址 443 埠拒絕連線,就是個黑洞):

`nordvpn.com` · `protonvpn.com` · `mullvad.net` · `surfshark.com` ·
`www.expressvpn.com` · `www.torproject.org` · `bridges.torproject.org`

**外部解析器全部逾時** —— 這正是 TCP/UDP 53 被擋的直接後果:
只有校內 resolver 通得過,而它會說謊。想繞過就必須把 DNS 包進 443。

## 這三種手法合起來的意思

校方的封鎖**幾乎全在應用層**:

- 埠只擋了 5 個 TCP、4 個 UDP,而且都是基礎設施用途(DNS、DoT、QUIC、SMB、NTP)
- VPN 的傳輸協定(WireGuard、OpenVPN、IKEv2)**完全沒擋**
- 真正的守門員是 **DNS 沉洞 + SNI 黑名單**,兩者都靠「認得出名字」運作

所以繞過的方法不是換埠,是**讓它認不出名字**:

| 對策 | 為什麼有效 |
|---|---|
| 自架網域的 DoH(443) | 名字不在黑名單上,而 443 沒擋 |
| SSH 隧道(22) | 22 沒擋,而且 SSH 之後的內容看不到 SNI |
| 自架 DNS | 校內 resolver 會沉洞,自己的不會 |

這也解釋了為什麼**公開的 DoH 供應商一個都不能用** ——
它們的名字全在名單上,而 IP 本身沒被擋:換 SNI 就通,帶真名就斷。

## 重新量一次

```sh
./scripts/verify-split.sh          # 分流是否照設計走
```

要重跑完整的封鎖測量(需要一台自己的主機當靶):方法寫在上面「方法」那節,
重點是**靶機要確認真的有人在監聽**,否則量到的是自己防火牆的行為。

> 測量日期 2026-07-31。封鎖清單會變 —— `dns.adguard-dns.com` 與 `doh.sb`
> 今天還通,不代表明天還通。這份表是快照,不是保證。
