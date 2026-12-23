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
| 埠 | 只用 22。自訂埠要寫在 root 的 `~/.ssh/config` |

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
ssh root@你的主機IP bash -s -- "$(cat ~/.ssh/id_ed25519.pub)" < server/setup-relay.sh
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
