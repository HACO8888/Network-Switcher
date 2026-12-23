// 北科 VPN:帳密的保存、開關,以及設定視窗。
//
// 帳密只存在使用者自己的鑰匙圈。助手連線時才拿到,而且只放在記憶體 ——
// 所以重開機之後要由這個 App 負責把開著的 VPN 帶回來,助手自己做不到。

import Security
import SwiftUI

/// 鑰匙圈裡的一筆:帳號與密碼。
enum CampusAccount {
    private static let service = "tw.haco.netswitcher.campus-vpn"

    static func load() -> (user: String, password: String)? {
        var item: CFTypeRef?
        let status = SecItemCopyMatching([
            kSecClass: kSecClassGenericPassword, kSecAttrService: service,
            kSecReturnAttributes: true, kSecReturnData: true,
        ] as CFDictionary, &item)
        guard status == errSecSuccess, let found = item as? [CFString: Any],
              let user = found[kSecAttrAccount] as? String, let data = found[kSecValueData] as? Data
        else { return nil }
        return (user, String(decoding: data, as: UTF8.self))
    }

    /// 只要帳號的話不碰密碼,鑰匙圈就不會跳出詢問。
    static func user() -> String? {
        var item: CFTypeRef?
        let status = SecItemCopyMatching([
            kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecReturnAttributes: true,
        ] as CFDictionary, &item)
        return status == errSecSuccess ? (item as? [CFString: Any])?[kSecAttrAccount] as? String : nil
    }

    /// 回傳 nil 代表成功。先刪再加:帳號也可能換,而帳號是這一筆的鍵。
    static func save(user: String, password: String) -> String? {
        delete()
        let status = SecItemAdd([
            kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: user,
            kSecAttrLabel: "Network Switcher 北科 VPN", kSecValueData: Data(password.utf8),
        ] as CFDictionary, nil)
        guard status != errSecSuccess else { return nil }
        return "存不進鑰匙圈:\(SecCopyErrorMessageString(status, nil) as String? ?? "錯誤 \(status)")"
    }

    static func delete() {
        SecItemDelete([kSecClass: kSecClassGenericPassword, kSecAttrService: service] as CFDictionary)
    }
}

struct VPNState: Equatable {
    var phase = "off"
    var message = ""
    var kind = ""
    var address = ""
    var ready = true

    init() {}
    init(_ json: [String: Any]) {
        phase = json["phase"] as? String ?? phase
        message = json["message"] as? String ?? message
        kind = json["kind"] as? String ?? kind
        address = json["address"] as? String ?? address
        ready = json["ready"] as? Bool ?? ready
    }
}

@MainActor
@Observable
final class CampusVPNStore {
    private(set) var state = VPNState()
    private(set) var user: String? = CampusAccount.user()
    /// 使用者要不要它開著。跟「現在有沒有連上」分開:重開機、換網路之後靠這個知道該不該帶回來。
    private(set) var wanted = UserDefaults.standard.bool(forKey: "campusVPN.wanted") {
        didSet { UserDefaults.standard.set(wanted, forKey: "campusVPN.wanted") }
    }
    /// 學校拒絕過現在存的這組。存起來是因為助手重啟就忘了 —— 而再送一次就多一次鎖帳號的風險。
    private(set) var rejected = UserDefaults.standard.bool(forKey: "campusVPN.rejected") {
        didSet { UserDefaults.standard.set(rejected, forKey: "campusVPN.rejected") }
    }
    private(set) var hidden = UserDefaults.standard.bool(forKey: "campusVPN.hidden") {
        didSet { UserDefaults.standard.set(hidden, forKey: "campusVPN.hidden") }
    }
    var problem: String?

    @ObservationIgnored private var lastAutomatic = Date.distantPast
    @ObservationIgnored private var sending = false

    var busy: Bool { sending || state.phase == "connecting" || state.phase == "stopping" }

    func hide(_ on: Bool) { hidden = on }

    /// 每次輪詢帶回來的狀態。
    func update(_ json: [String: Any]?, online: Bool) {
        guard let json else { return }
        state = VPNState(json)
        guard !sending else { return }
        switch state.kind {
        case "rejected" where state.phase == "failed":
            rejected = true
            wanted = false
        case "locked", "input", "other":
            // 這幾種都要人來決定下一步,開關留在「開」會讓人以為它還在努力。
            if state.phase == "failed" { wanted = false }
        default:
            break
        }
        // 重開機、助手更新之後:使用者要它開著,而助手那邊什麼都沒有。
        if wanted, state.phase == "off", online, !rejected, state.ready,
           Date().timeIntervalSince(lastAutomatic) > 60 {
            lastAutomatic = Date()
            connect()
        }
    }

    /// 回傳 false 代表還沒有可以用的帳密,要先去設定。
    func set(_ on: Bool) -> Bool {
        problem = nil
        guard on else {
            wanted = false
            send("vpn-down")
            return true
        }
        guard user != nil, !rejected else { return false }
        wanted = true
        lastAutomatic = Date()
        connect()
        return true
    }

    private func connect() {
        guard let account = CampusAccount.load() else {
            user = CampusAccount.user()
            wanted = false
            problem = "讀不到鑰匙圈裡的密碼,請重新輸入"
            return
        }
        guard let json = try? JSONSerialization.data(withJSONObject: ["user": account.user, "password": account.password])
        else { return }
        send("vpn-up \(json.base64EncodedString())")
    }

    private func send(_ command: String) {
        sending = true
        Task {
            let answer = await Helper.request(command)
            // 馬上再問一次現況,開關才不會先閃回舊的位置。
            if case .success(let r) = await Helper.request("status", timeout: Helper.queryTimeout),
               let vpn = r.json["vpn"] as? [String: Any] { state = VPNState(vpn) }
            sending = false
            if case .failure(let e) = answer {
                problem = e.localizedDescription
                wanted = false
            }
        }
    }

    /// 回傳 nil 代表成功。
    func save(user name: String, password: String) -> String? {
        let name = name.trimmingCharacters(in: .whitespaces)
        if let why = CampusAccount.save(user: name, password: password) { return why }
        user = name
        rejected = false
        problem = nil
        return nil
    }

    func forget() {
        if state.phase != "off" || wanted { _ = set(false) }
        CampusAccount.delete()
        user = nil
        rejected = false
        problem = nil
    }

    // MARK: 給畫面用

    var isOn: Bool { wanted || state.phase == "on" || state.phase == "connecting" }

    var statusText: String {
        if !state.ready { return "還缺 openconnect,按齒輪看怎麼裝" }
        if user == nil { return "還沒設定帳號" }
        if rejected { return "帳號或密碼不對,請更新" }
        switch state.phase {
        case "on": return state.address.isEmpty ? "已連線" : "已連線 · \(state.address)"
        case "connecting", "stopping": return state.message + "…"
        case "failed": return state.message
        default: return wanted ? "等待連線…" : "未連線"
        }
    }

    var symbol: String {
        if rejected || state.phase == "failed" { return "exclamationmark.triangle.fill" }
        return state.phase == "on" ? "graduationcap.fill" : "graduationcap"
    }

    var tint: Color {
        if rejected || state.phase == "failed" { return .orange }
        return state.phase == "on" ? .green : .secondary
    }
}

/// 面板裡的開關列。
struct CampusVPNRow: View {
    @Bindable var store: CampusVPNStore
    let openSettings: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Image(systemName: store.symbol).foregroundStyle(store.tint).frame(width: 18).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 0) {
                    Text("北科 VPN").font(.callout)
                    Text(store.statusText).font(.small).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                if store.busy { ProgressView().controlSize(.mini) }
                Button(action: openSettings) { Image(systemName: "gearshape") }
                    .buttonStyle(.borderless)
                    .help("設定北科 VPN 的帳號密碼")
                    .accessibilityLabel("設定北科 VPN")
                Toggle("北科 VPN", isOn: Binding(get: { store.isOn }, set: { on in
                    // 還沒有帳密就直接帶去填,不要讓開關彈回去又什麼都不說。
                    if !store.set(on) { openSettings() }
                }))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .labelsHidden()
                .disabled(store.busy && !store.isOn)
            }
            if let problem = store.problem { Banner(text: problem) { store.problem = nil } }
        }
    }
}

struct CampusVPNSettings: View {
    @Bindable var store: CampusVPNStore
    @State private var user = ""
    @State private var password = ""
    @State private var problem: String?
    @State private var saved = false
    @State private var confirmForget = false

    private var ready: Bool { !user.trimmingCharacters(in: .whitespaces).isEmpty && !password.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "graduationcap.fill").font(.title).foregroundStyle(Color.accentColor)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("北科 VPN").font(.headline)
                    Text("在校外也能用 i學園等校內系統。只有校內網站走 VPN,其他流量不受影響。")
                        .font(.small).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }

            if !store.state.ready {
                Banner(text: "還缺一個工具。在終端機執行 brew install openconnect,再重跑一次安裝程式", kind: .warning)
            }
            if store.rejected {
                Banner(text: "學校不接受目前存的帳號密碼。連續錯 5 次會鎖住帳號,所以更新之前不會再試。", kind: .warning)
            }
            if let problem { Banner(text: problem) { self.problem = nil } }
            if saved { Banner(text: "已儲存,正在連線", kind: .info) { saved = false } }

            Form {
                TextField("學號", text: $user, prompt: Text("跟校園入口網相同"))
                    .textContentType(.username)
                    .autocorrectionDisabled()
                SecureField("密碼", text: $password,
                            prompt: Text(store.user == nil ? "校園入口網的密碼" : "已儲存,要更改再輸入"))
                    .textContentType(.password)
                    .onSubmit { if ready { save() } }
            }

            Label("帳號密碼存在這台 Mac 的鑰匙圈,只會送到學校的 VPN 主機。", systemImage: "lock.fill")
                .font(.small).foregroundStyle(.secondary)

            Toggle(isOn: Binding(get: { !store.hidden }, set: { store.hide(!$0) })) {
                Text("在選單列面板顯示北科 VPN")
            }

            HStack {
                if store.user != nil {
                    Button(role: .destructive) { confirmForget = true } label: {
                        Label("刪除帳號", systemImage: "trash")
                    }
                }
                Spacer()
                Button(action: save) { Label("儲存並連線", systemImage: "checkmark") }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!ready || store.busy)
            }
        }
        .padding(20)
        .frame(width: 420)
        .onAppear { user = store.user ?? "" }
        .confirmationDialog("刪除北科 VPN 的帳號?", isPresented: $confirmForget) {
            Button("刪除", role: .destructive) { store.forget(); user = ""; password = "" }
        } message: {
            Text("會先中斷 VPN,再從鑰匙圈刪掉學號與密碼。")
        }
    }

    private func save() {
        problem = store.save(user: user, password: password)
        guard problem == nil else { return }
        password = ""
        saved = store.set(true)
    }
}
