<p align="center"><img src="docs/icon.png" width="112" alt=""></p>
<h1 align="center">Network Switcher</h1>
<p align="center">讓被封鎖的網路照樣能用的 macOS 選單列 App,而且自己判斷什麼時候該開。</p>
<p align="center"><b>繁體中文</b> · <a href="README.en.md">English</a></p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/panel-dark.png">
    <img src="docs/panel-light.png" width="362" alt="選單列面板:DNS、跳板、WARP 與 WireGuard 的狀態和開關">
  </picture>
</p>

校園或公司網路常常不只擋 DNS:公開的加密 DNS 會被切斷、VPN 網域查不到、Tailscale 登不進去。
Network Switcher 用一台你自己的 SSH 主機當跳板,**只有被擋的東西繞過去,其餘照樣直連**。

## 功能

- **自動判斷**:連上網路時偵測有沒有被擋,需要才開跳板。去過的網路會記住,下次立刻套用。
- **只繞需要繞的**:每個目的地分別測直連、WARP、跳板,挑走得通的那條。
- **加密 DNS**:查詢經 HTTPS 送出,可以用自架或公開的端點。
- **Tailscale 直接能用**:控制平面與所有中繼節點自動處理。
- **跟 Cloudflare WARP 共存**:面板上就能開關,排除清單自動維護。
- **同時開多條 WireGuard**:匯入設定檔就能用,不會改掉全機的 DNS。
- **北科 VPN**:存好學號密碼,一個開關就能在校外用 i學園等校內系統,其他流量不受影響。
- **看得懂的紀錄**:剛才發生了什麼、哪裡出問題,一鍵複製診斷資訊。

## 需要什麼

- macOS 14 以上(Apple Silicon 或 Intel)
- [Homebrew](https://brew.sh)
- 一台放在會擋你的網路之外的主機。各種 Linux、Windows、NAS(Docker)都可以,最小的方案就夠(1 vCPU / 512 MB)。
  [支援的系統與安裝方法](docs/relay-host-setup.md#哪些系統可以當跳板)

主機離你越近越好,走跳板的流量都要繞經它。台灣的使用者可以考慮
[Lazco Cloud](https://cloud.lazco.tw)(在地節點)。

## 安裝

打開「終端機」,貼上這一行:

```sh
bash -c "$(curl -fsSL https://raw.githubusercontent.com/HACO8888/Network-Switcher/main/get.sh)"
```

它會下載最新版、確認簽章,再一步一步帶你裝好。**更新**也是同一行,會沿用原本的設定。

**自己下載**:到 [Releases](https://github.com/HACO8888/Network-Switcher/releases) 下載 dmg,打開後執行:

```sh
bash "/Volumes/Network Switcher/quick-install.sh"
```

**從原始碼**(需要 Xcode Command Line Tools):

```sh
git clone https://github.com/HACO8888/Network-Switcher.git
cd Network-Switcher
./quick-install.sh
```

安裝程式會一步一步帶你做完:裝好需要的工具、準備 SSH 金鑰、設定跳板主機、產生設定檔、安裝。
中途失敗的話,修好再重跑就行,做過的步驟會跳過。

<details>
<summary>其他用法</summary>

```sh
./quick-install.sh root@203.0.113.10            # 直接指定跳板主機
./quick-install.sh relay@203.0.113.10:2222      # SSH 不在 22 埠
./quick-install.sh --key ~/.ssh/relay root@…    # 用另一把金鑰(沒有就幫你產)
./quick-install.sh --relay-only root@…          # 只設定主機與 config.sh,不安裝
```

想全部自己來:`cp config.example.sh config.sh`,填好之後 `./build.sh && sudo ./install.sh`。
主機端的細節見 [docs/relay-host-setup.md](docs/relay-host-setup.md)。

</details>

## 使用

點選單列的路牌圖示:

| 圖示 | 意思 |
|---|---|
| 直行箭頭 | 全部直連 |
| 岔路 | 被擋的目的地走跳板,其餘直連 |
| 轉彎箭頭 | 所有 TCP 連線都走跳板 |
| 驚嘆號 | 有東西壞了,點開會說明是哪一個 |
| Wi-Fi 斜線 | 沒有網路 |

**跳板**平常留在「自動」就好。**DNS** 選「牆外的世界」會用加密 DNS,「原始狀態」用網路自己給的。
某個網站老是連不上?到「路由」把它加進**監看目標**,會當場測試並告訴你結果。

**北科 VPN** 需要 `openconnect`:執行 `brew install openconnect`,再重跑一次安裝。帳號密碼存在你的鑰匙圈;學校拒絕過的密碼不會再送第二次,
避免帳號被鎖。不是北科的學生可以在它的設定裡把這一列藏起來。

> WARP 開著的時候跳板不會作用,流量都走 WARP。需要跳板就先把 WARP 關掉。

## 遇到問題

打開面板的「紀錄」,可以只看問題,也可以按「複製診斷資訊」。內容包含你的 IP 與網路名稱,貼給別人前先看一眼。

| 狀況 | 怎麼辦 |
|---|---|
| 顯示「助手連不上」 | 剛安裝或更新的話等幾秒;一直這樣就重跑 `sudo ./install.sh` |
| 顯示「跳板中斷」 | 面板會寫原因。先確認 `ssh 使用者@跳板主機` 登得進去 |
| 切到「牆外的世界」後網頁打不開 | 先切回「原始狀態」,再檢查 `config.sh` 的 `DOH_URL` 連不連得到 |
| 檢查整套設定 | `./scripts/verify-split.sh`(在原始碼目錄) |

移除:`sudo ./uninstall.sh`

## 安全性

- 改 DNS 與路由需要 root,所以有一支常駐的助手。它只接受固定的幾個指令,而且只對這台 Mac 的管理者開放。
- 所有走跳板的流量都會經過你的主機。「智慧」與「自動」模式下只有路由清單上的那些。
- 助手以 root 執行的工具(`sshuttle`、`wireguard-go`、`openconnect`),安裝時會複製一份到只有管理者改得動的地方,
  不直接執行 Homebrew 的檔案。所以用 `brew upgrade` 更新工具之後,要重跑一次安裝才會生效。
- `config.sh` 含你的主機位址,不會進版控。

請遵守你所在網路的使用規範與當地法律。

## 開發

```sh
./build.sh                  # 編譯
./scripts/test-helper.sh    # 測試
sudo ./install.sh           # 裝到這台
./package.sh                # 產生可以發佈的 dmg
```

設計決定與踩過的坑都在 [docs/internals.md](docs/internals.md),封鎖手法的實測在 [docs/campus-blocking.md](docs/campus-blocking.md)。

## 授權

[MIT](LICENSE)。使用到的 [sshuttle](https://github.com/sshuttle/sshuttle)、
[wireguard-go](https://git.zx2c4.com/wireguard-go/) 等工具各有自己的授權,由 Homebrew 另外安裝,不包含在這裡。
