// Network Switcher — 選單列切換器
//
// 本身不需要 root。所有特權操作交給常駐的 helper daemon(unix socket)。
//
//   HelperClient    跟 helper 說話
//   Switcher        面板背後的狀態與動作
//   StatusPanel     選單列面板
//   RelayManager / WireGuardViews / LogView   三個視窗
//
// 選單列圖示表達跳板狀態,不是 DNS 模式。DNS 模式是使用者手動選的、很少變;
// 跳板是自動判斷的、而且會壞(SSH 一斷 sshuttle 就結束)。一眼要看到的是後者。

import AppKit
import SwiftUI

@main
struct NetworkSwitcherApp: App {
    @State private var switcher = Switcher()

    init() { Self.replaceOthers() }

    /// 選單列上只留一個,後來的取代先來的。
    ///
    /// 系統平常會擋重複開啟,但登入時自動啟動的那個是 launchd 直接執行的,不經過那道檢查 ——
    /// 更新之後、或自己又從 Applications 點一次,選單列上就會出現兩個一樣的圖示。
    /// 留新的:更新時舊的那個還是舊版。
    private static func replaceOthers() {
        guard let id = Bundle.main.bundleIdentifier else { return }
        let me = NSRunningApplication.current.processIdentifier
        for other in NSRunningApplication.runningApplications(withBundleIdentifier: id)
        where other.processIdentifier != me { other.terminate() }
    }

    var body: some Scene {
        MenuBarExtra {
            StatusPanel(switcher: switcher)
        } label: {
            // template image:系統會依選單列明暗自動上色。
            Image(nsImage: switcher.icon.image())
                .accessibilityLabel("Network Switcher — \(switcher.headline)")
        }
        // .menu 只放得下純文字,排不出層級。狀態面板需要 .window。
        .menuBarExtraStyle(.window)

        // 面板裡塞不下清單編輯,各自開視窗。
        Window("路由與網域", id: "relay-manager") { RelayManagerView() }
            .windowResizability(.contentMinSize)
        Window("WireGuard", id: "wg-manager") { WireGuardManagerView(store: switcher.wireguard) }
            .windowResizability(.contentMinSize)
        Window("北科 VPN", id: "campus-vpn") { CampusVPNSettings(store: switcher.campus) }
            .windowResizability(.contentSize)
        Window("紀錄", id: "log") { LogView() }
            .windowResizability(.contentMinSize)
    }
}
