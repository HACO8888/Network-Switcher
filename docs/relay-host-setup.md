# 跳板主機

跳板是這個專案裡唯一你得自己準備的東西。它的工作很單純:**待在會擋你的那個網路之外**,
然後把你指定的目的地代收代送。

沒有它,被 SNI 過濾切斷的連線(Tailscale 控制平面、DERP、公開 DoH 供應商)一條都救不回來 ——
因為問題不在你的機器上,而在你跟目的地之間。

## 需要多好的機器

低到有點反直覺:

| 項目 | 需求 |
|---|---|
| CPU / RAM | 1 vCPU / 512 MB 跑得動 |
| 軟體 | **SSH + python3**,就這樣 |
| 網路 | 位置比規格重要 —— 越近延遲越低 |
| 埠 | 預設 22;別的埠寫成 `root@主機:2222` |

不需要安裝 sshuttle、不需要 root 常駐程式、不需要開任何額外的埠。
sshuttle 會把伺服器端的程式碼**臨時送過去**,用遠端的 python3 執行,連線結束就沒了。

**位置的影響比規格大得多。** 所有走跳板的流量都要繞經這台,所以它跟你之間的延遲
會直接加在每一條被導走的連線上。台灣的使用者選台灣或鄰近節點,體感差異很明顯。

## 推薦:Lazco Cloud

<a href="https://cloud.lazco.tw">
  <img src="https://cdn.lazco.tw/brand/logotype-dark.png" alt="Lazco Cloud" width="220">
</a>

**[cloud.lazco.tw](https://cloud.lazco.tw)** — 台灣在地節點,延遲低、開通快,
最小的方案就足以當跳板。

任何能 SSH 的 Linux 主機都可以用(自家的樹莓派、公司的閒置機器、任何 VPS),
這裡推薦它只是因為對台灣使用者來說「近」這件事最實際。

## 一鍵設定

開好機器、拿到 IP 之後,在**你的 Mac** 上跑:

```sh
./quick-install.sh root@你的主機IP
```

它會順便把 Mac 這邊也裝好;只想設定主機的話加 `--relay-only`。
主機上實際執行的是 `server/setup-relay.sh`,要單獨跑:

```sh
ssh root@你的主機IP sh -s -- "$(cat ~/.ssh/id_ed25519.pub)" < server/setup-relay.sh
```

它會:

1. 確認(必要時安裝)`python3`
2. 把你的公鑰加進 `authorized_keys`
3. 關掉密碼登入。`quick-install.sh` 會先實際用金鑰登入一次,成功才問你要不要關;單獨跑時只確認公鑰格式有效
4. 設定 `ClientAliveInterval`,免得閒置的 sshuttle 連線被中間設備靜默斷掉
   (症狀是跳板「用一用就掉」)
5. 確認這台連得到外面

還沒有 SSH 金鑰的話先產一把:

```sh
ssh-keygen -t ed25519 -C "network-switcher"
```

## 哪些系統可以當跳板

`quick-install.sh` 會自己認系統、選對的套件管理員。下面這些都用 `scripts/test-relay-hosts.sh` 實測過:
從只有密碼登入開始,放金鑰、關密碼、最後真的用 sshuttle 經過它連到別的地方。

| 系統 | 測過的版本 |
|---|---|
| Debian / Kali | 11、12、13 / rolling |
| Ubuntu | 20.04、22.04、24.04(含用 `ubuntu` 這種帳號加 sudo 登入) |
| Fedora | 最新版 |
| RHEL 系 | Rocky 8、9,AlmaLinux 10,CentOS Stream 9,Oracle Linux 9 |
| Amazon Linux | 2、2023 |
| openSUSE | Leap 15、Tumbleweed |
| Alpine | 3.16、最新版 |
| Arch / Void / Photon OS | 最新版 / 最新版 / 5 |
| Windows | Windows Server 2025(見下面) |

也支援但**沒有實測**:Gentoo、Solus、OpenWrt、FreeBSD、OpenBSD、NetBSD。
NixOS 的套件要寫在設定檔裡,腳本會告訴你要加哪一行。

不是 root 也可以,寫成 `ubuntu@主機` 就好;要安裝 python3 時需要免密碼的 sudo。

### 用 Docker(NAS、或不想動到主機設定)

Synology、QNAP、Unraid、TrueNAS,任何有 Docker 的機器:

```sh
docker run -d --name relay --restart unless-stopped -p 2222:22 \
  -v network-switcher-relay:/data \
  -e PUBLIC_KEY="貼上你 Mac 的公鑰" \
  ghcr.io/haco8888/network-switcher-relay
```

公鑰在 Mac 上用 `cat ~/.ssh/id_ed25519.pub` 看,沒有的話先跑 `ssh-keygen -t ed25519`。
之後在 Mac 上跑 `./quick-install.sh relay@主機IP:2222`。

容器裡只有 SSH 與 python3,只能用金鑰登入,沒有 root 登入、沒有任何 SSH 轉發。
`/data` 放主機金鑰,**不要省略那個 volume** —— 重建時換了金鑰,Mac 會當成主機被冒充而拒絕連線。

### Windows

Windows 10(2004 以上)或 11。用**系統管理員身分**開 PowerShell:

```powershell
irm https://raw.githubusercontent.com/HACO8888/Network-Switcher/main/server/relay-windows.ps1 -OutFile relay.ps1
powershell -ExecutionPolicy Bypass -File .\relay.ps1
```

它會問你 Mac 的公鑰,然後在 WSL 裡跑跟上面同一份跳板,開機自動啟動。看不到 Windows 的檔案。
沒裝過 WSL 的話會先幫你裝,重開機後再跑一次。移除:同一個指令後面加 `-Remove`。

電腦在路由器後面的話,要把 TCP 2222 轉給它,Mac 上填對外的 IP。

## 填進設定檔

```sh
cp config.example.sh config.sh
$EDITOR config.sh
```

```sh
RELAY_HOST="root@你的主機IP"
RELAY_KEY=""                      # 留空 = 用 ~/.ssh/id_ed25519
```

`config.sh` 不進版控,裡面是你自己的主機位址。

## 為什麼金鑰要 root 讀得到

helper 是以 root 執行的 LaunchDaemon,sshuttle 由它啟動 —— 所以那把私鑰得是 root
讀得到的檔案。`install.sh` 預設指向安裝時那個使用者的 `~/.ssh/id_ed25519`,
root 本來就讀得到,不用另外搬。

金鑰放在別的地方就在 `config.sh` 的 `RELAY_KEY` 指明路徑。

## 驗證

```sh
ssh root@你的主機IP 'python3 -V && echo OK'
```

看得到版本號跟 `OK` 就成了。裝完 Network Switcher 之後用 `./scripts/verify-split.sh`
檢查分流有沒有照設計走。

## 這台看得到什麼

誠實講:**所有走跳板的流量都會經過它**,而它是你自己的機器。

用「智慧」模式的話走過去的只有路由表上那幾條(Tailscale 的基礎設施 + 你自己指定的),
其餘一律直連 —— 選單的「路由與網域…」隨時看得到完整清單。
「全部」模式則是所有 TCP 都過去,那就真的是一條全流量隧道了。

而 SSH 本身是加密的,所以你跟跳板之間的網路(校網、公共 Wi-Fi)只看得到
「這台機器在跟某個 IP 的 22 埠說話」,看不到內容。
