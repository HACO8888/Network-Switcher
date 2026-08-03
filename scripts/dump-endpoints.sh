#!/bin/bash
# 產生 docs/endpoints.md —— Tailscale 與 Cloudflare 的端點清冊。
#
#   ./scripts/dump-endpoints.sh > docs/endpoints.md
#
# 這份必須可以重新產生:DERP 節點會增減、控制平面會擴充,
# 手抄一次就過期,而過期的清單比沒有清單更糟 —— 它看起來還是對的。
set -uo pipefail

TS="$(command -v tailscale || echo /usr/local/bin/tailscale)"
DOH="127.0.0.2"     # 自家轉發器;校內解析器會對部分網域說謊

# 解析用自家 DoH,拿不到就退回系統解析器。
resolve() { # $1=主機 $2=型別
	local out
	out="$(dig +short +time=4 +tries=1 "@$DOH" "$1" "$2" 2>/dev/null |
		grep -vE '[a-z]$' | sort -V | tr '\n' ' ')"
	[ -n "$out" ] || out="$(dig +short +time=4 +tries=1 "$1" "$2" 2>/dev/null |
		grep -vE '[a-z]$' | sort -V | tr '\n' ' ')"
	echo "${out% }"
}

cat <<'HEAD'
# 端點清冊 — Tailscale 與 Cloudflare

這個專案要處理的所有位址都在這裡。兩個用途:

- **跳板路由**:哪些目的地要走 SSH 隧道(因為直連會被 SNI 過濾切斷)
- **WARP 排除**:哪些位址不該被 WARP 接管(否則 Tailscale 會兩個隧道打架)

> 用 `./scripts/dump-endpoints.sh > docs/endpoints.md` 重新產生。
> DERP 節點會增減,**手抄的清單會安靜地過期** —— 它看起來還是對的。
HEAD

printf '\n> 產生時間:%s\n' "$(date '+%Y-%m-%d %H:%M %Z')"

# ── Tailscale ──────────────────────────────────────────────────────────
cat <<'HEAD'

## Tailscale

### 網段總表

| 網段 | 用途 | 跳板路由 | WARP 排除 |
|---|---|---|---|
| `192.200.0.0/24` | 控制平面 IPv4 | ✅ 種子 | ❌ **不要**(見下) |
| `2606:b740:49::/48` | 控制平面 IPv6 | — | ✅ |
| `199.165.136.0/24` | logging IPv4 | ✅ 種子 | ❌ **不要**(見下) |
| `2606:b740:1::/48` | logging IPv6 | — | ✅ |
| `100.64.0.0/10` | tailnet CGNAT(資料平面) | ❌ **絕不** | ✅ |
| `fd7a:115c:a1e0::/48` | tailnet ULA | ❌ **絕不** | ✅ |
| `100.100.100.100` | MagicDNS 解析器 | — | — |

`100.64.0.0/10` 導進跳板會讓 tailnet 內部通訊全斷,而且症狀極難認:
sshuttle 是本機 proxy,TCP 立刻握手成功,要送資料時才發現對端不可達。
IPv6 的兩條控制平面網段只做 WARP 排除,不進跳板 —— sshuttle 這邊只送 IPv4 路由。

**IPv4 的控制平面與 logging 反過來:進跳板、但不要在 WARP 排除。**
WARP 的排除是用路由切割實作的(把周圍網段包住、把目標 IP 留在實體介面),
那會跟 sshuttle 的 pf 重導打架 —— 同一個網段不要讓兩邊都想接手。

### 控制平面與 logging
HEAD

printf '\n| 主機 | IPv4 | IPv6 |\n|---|---|---|\n'
for h in controlplane.tailscale.com login.tailscale.com api.tailscale.com log.tailscale.com; do
	printf '| `%s` | `%s` | `%s` |\n' "$h" "$(resolve "$h" A)" "$(resolve "$h" AAAA)"
done

cat <<'HEAD'

`login` 與 `api` 是 `controlplane` 的 CNAME,所以位址同一組 —— 但**網域各自都要
加進 WARP 的排除清單**,那份清單比對的是名字不是位址。

### DERP 中繼節點

資料平面的中繼。走 TCP 443 連 `derpNN?.tailscale.com`,主機名同樣被 SNI 過濾
切斷 —— 所以**只導控制平面不夠**,Tailscale 會登入成功但卡在
`no-derp-connection`。

節點散在不相鄰的網段,沒辦法用一兩條種子涵蓋,所以 helper 直接跟
`tailscale debug derp-map` 要,判定被擋時整批加進路由。
HEAD

if [ -x "$TS" ]; then
	"$TS" debug derp-map 2>/dev/null | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    print("\n> 讀不到 derp-map(Tailscale 沒在跑?)"); sys.exit(0)
regions = d.get("Regions") or {}
if not regions:
    print("\n> derp-map 是空的"); sys.exit(0)

nodes4 = sum(1 for r in regions.values() for n in (r.get("Nodes") or []) if n.get("IPv4"))
print(f"\n共 **{len(regions)} 個區域、{nodes4} 個 IPv4 節點**。\n")
print("| 區域 | 代碼 | 節點 | IPv4 | IPv6 |")
print("|---|---|---|---|---|")
for rid in sorted(regions, key=lambda x: int(x)):
    r = regions[rid]
    for i, n in enumerate(r.get("Nodes") or []):
        name = r.get("RegionName", "") if i == 0 else ""
        code = r.get("RegionCode", "") if i == 0 else ""
        host = n.get("HostName") or ""
        v4 = n.get("IPv4") or ""
        v6 = n.get("IPv6") or ""
        print(f"| {name} | {code} | `{host}` | `{v4}` | `{v6}` |")

nets = sorted({".".join(n["IPv4"].split(".")[:3]) + ".0/24"
               for r in regions.values() for n in (r.get("Nodes") or []) if n.get("IPv4")})
print(f"\n收斂成 /24 之後仍有 **{len(nets)} 段不相鄰的網段**:\n")
print("```")
for i in range(0, len(nets), 4):
    print("  ".join(f"{x:<18}" for x in nets[i:i+4]).rstrip())
print("```")
'
else
	printf '\n> 找不到 tailscale 指令,這一節略過。\n'
fi

# ── Cloudflare ─────────────────────────────────────────────────────────
cat <<'HEAD'

## Cloudflare

### WARP

| 用途 | 位址 | 備註 |
|---|---|---|
| DoH 解析器 | `162.159.36.1` · `162.159.46.1` | WARP 自己的 DNS,SNI 是 `cloudflare-dns.com` |
| DoH 解析器 IPv6 | `2606:4700:4700::1111` · `2606:4700:4700::1001` | |
| WireGuard 端點 | UDP **2408** | 實測校網沒擋 |
| MASQUE 端點 | TCP/UDP **443** | UDP 443 被校網擋 → 會退回 WireGuard |

**WARP 的解析器名字在校網的 SNI 黑名單上。** 症狀是 WARP 卡在
`Connectivity check failed due to DNS Lookup Failed` 連不上。

⚠️ **不要把 `cloudflare-dns.com` 加進跳板的監看清單。** 探測器會學到它的位址、
寫進路由,於是 WARP 自己的 DNS 查詢被導進 SSH 隧道 —— 連線檢查就永遠過不了。
這是實際踩過的,清掉之後 WARP 十秒內就連上。
HEAD

printf '\n### 公開解析器\n\n| 主機 | IPv4 | IPv6 | 校網 |\n|---|---|---|---|\n'
while IFS='|' read -r host verdict; do
	[ -z "$host" ] && continue
	printf '| `%s` | `%s` | `%s` | %s |\n' \
		"$host" "$(resolve "$host" A)" "$(resolve "$host" AAAA)" "$verdict"
done <<'LIST'
cloudflare-dns.com|❌ SNI 過濾
one.one.one.one|❌ SNI 過濾
dns.google|❌ SNI 過濾
dns.quad9.net|❌ SNI 過濾
dns.adguard-dns.com|✅ 還沒被列入
doh.sb|✅ 還沒被列入
LIST

cat <<'HEAD'

黑名單是逐一列舉的 —— `dns.adguard-dns.com` 與 `doh.sb` 跟上面那些是一樣的東西
(公開 DoH),只是還沒被加進去。**這也是自架網域必然可用的原因**:
它不可能出現在一份人工維護的清單上。

完整的封鎖實測見 [campus-blocking.md](campus-blocking.md)。

### WARP 的預設排除清單

`warp-cli tunnel ip list` 會列出目前生效的完整清單。預設就含 RFC1918、
link-local、multicast 與 `100.64.0.0/10`(所以 tailnet 資料平面本來就是直連的),
本專案另外加的是控制平面、logging、tailnet ULA 與**自家跳板主機**。

跳板主機那條不在 Tailscale 官方文件的表上,但必須加:不排除的話 sshuttle 的
SSH 會包在 WARP 裡面,變成隧道套隧道 —— 自家跳板的意義就是不依賴 WARP,
結果反而綁死在一起。
HEAD
