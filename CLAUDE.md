# Network Switcher — 專案規則

## 動手前

- **編譯用 `./build.sh`,不要相信編輯器的紅字。** SourceKit 會對 `Sources/Helper/*.swift` 大量報
  `Cannot find 'run' in scope` / `Cannot infer contextual base` —— 那是跨檔索引沒跟上,
  `run` 在 `Shell.swift`、`Log` 在 `Log.swift`。`build.sh` 通過才算數。
  同理 `DNSSwitcherApp.swift` 的 `'main' attribute cannot be used in a module that contains top-level code`
  也是假錯誤(App 與 helper 是兩個編譯單元)。
- **安裝要 `sudo ./install.sh`,而且需要密碼。** agent 跑不了,要請使用者自己執行。
  **改了 `Sources/Helper/` 或 `Sources/Forwarder/` 就一定要重裝才會生效** ——
  跑著的是 `/usr/local/libexec/` 底下那份,不是 `build/`。
- README 給使用者看(中英各一份,要一起改),設計筆記在 `docs/internals.md`。
- 驗證用 `./scripts/verify-split.sh`,它會一次檢查跳板、WARP 排除清單、Tailscale 與分流。
- **簽章是自動的,不要手動 codesign。** `build.sh` 與 `package.sh` 會偵測
  Developer ID Application 憑證:有就用它簽(含 hardened runtime 與時間戳),
  沒有就退回 ad-hoc。存過 `notary` 鑰匙圈憑證的話 `package.sh` 還會自動公證並釘票據。
  **ad-hoc 簽章是內容雜湊,每次重建都會變** —— 反覆重建再覆蓋同一個 bundle id
  會讓系統對它的快取身分對不上,實測會出現「App 啟動後立刻 exit 0、沒有任何訊息」。

## 不要做的事

- **不要把 WARP 自己要用的東西加進跳板的監看清單或路由。**
  WARP 的 DoH 解析器是 `cloudflare-dns.com`;把它的位址導進 SSH 隧道會讓 WARP
  卡在 `Connectivity check failed due to DNS Lookup Failed` 永遠連不上。
  詳見 `docs/internals.md` 的「不要把 WARP 的解析器導進跳板」。
- **不要用預設路由去偵測「這個網路擋不擋 Tailscale」。** `tailscaled` 會繞過其他 VPN
  直接走實體介面,而 WARP 連著時預設路由是 utun —— 量錯路會得到相反的結論。
  對照組走預設路由、探測綁實體介面,兩者不能互換。
- **不要讓 root 執行使用者改得動的檔案。** 新工具要加進 `protect-tools.sh` 並用 `Tools.path()`;
  不需要 root 的用 `runAsUser()`。理由見 `docs/internals.md`。
- **不要 commit 使用者在途的改動。** 這個 repo 的工作區經常同時有多個未完成的變更;
  只提交自己這次動到的檔案,`git add -A` 會把別人的東西一起帶走。
- **不要自己加 Claude 署名。**

## 寫程式的習慣

這份程式的註解密度偏高,而且寫的是**為什麼**與**踩過什麼坑**,不是「這行在做什麼」。
新增程式碼時比照辦理 —— 尤其是任何「看起來多餘、其實不能拿掉」的防護:
把當初的症狀寫下來,否則下一個人(或下一個 session)會把它當成冗餘刪掉。

範例(`DNSMode.swift`):

```swift
/// nil 代表「讀不到」,跟「沒設 DNS」(空陣列)是兩件完全不同的事。
///
/// 分不開的話會出人命:子指令失敗時 run() 把錯誤訊息放在 out 裡回來,
/// 舊版直接把那串字當成 DNS 伺服器清單 —— 於是 modeID 判成 "custom",
/// 自檢認定「模式跑掉了」,就自作主張把 DNS 重寫一遍。
```

同樣地,helper 是**常駐的 root daemon**,壞掉的樣子往往是「安靜地不做事」而不是崩潰。
任何新增的判斷,先問一次:**讀不到 / 量不到的時候會發生什麼?**
不知道的時候正確的動作是不動,不是猜。

## 這台機器的環境

`memory/` 有幾筆環境事實(WARP 帳號型態、線路特性、tailnet ACL),
動 WARP 或 Tailscale 相關的東西之前先看一眼。
