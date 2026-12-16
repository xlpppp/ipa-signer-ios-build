import SwiftUI
import Foundation
import Security
import UserNotifications

private struct BarkConfiguration: Codable, Equatable {
    let endpoint: String
    let deviceKey: String
    let foregroundEvents: Bool
}
private enum BarkFailure: LocalizedError {
    case invalidConfiguration, keychain(OSStatus), rejected
    var errorDescription: String? {
        switch self {
        case .invalidConfiguration: return "请输入完整 HTTPS Bark 地址（包含设备 Key）。"
        case .keychain(let status): return status == errSecMissingEntitlement ? "钥匙串权限不足（-34018）；请检查主 APP 的签名及 Keychain 授权。" : "钥匙串操作失败（OSStatus \(status)）。"
        case .rejected: return "Bark 请求未确认；请核对 API、设备 Key 与网络。"
        }
    }
}
private final class BarkNoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}
enum BarkNotifications {
    private static let keychain: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "org.ipasigner.bark", kSecAttrAccount as String: "config"]
    fileprivate static func validated(_ endpoint: String, key: String, foreground: Bool) throws -> BarkConfiguration {
        guard let url = URLComponents(string: endpoint.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme?.lowercased() == "https", let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil, url.path.hasSuffix("/push"), url.url != nil,
              !key.isEmpty, key.utf8.count <= 256, !key.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) }) else { throw BarkFailure.invalidConfiguration }
        return .init(endpoint: url.url!.absoluteString, deviceKey: key, foregroundEvents: foreground)
    }
    fileprivate static func load() throws -> BarkConfiguration? {
        var query = keychain; query[kSecReturnData as String] = true; query[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &value)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = value as? Data else { throw BarkFailure.keychain(status) }
        let config = try JSONDecoder().decode(BarkConfiguration.self, from: data)
        return try validated(config.endpoint, key: config.deviceKey, foreground: config.foregroundEvents)
    }
    fileprivate static func save(_ config: BarkConfiguration) throws {
        let data = try JSONEncoder().encode(config)
        var query = keychain; query[kSecValueData as String] = data; query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(query as CFDictionary, nil)
        if status == errSecDuplicateItem {
            let updateStatus = SecItemUpdate(keychain as CFDictionary, [kSecValueData as String: data] as CFDictionary)
            guard updateStatus == errSecSuccess else { throw BarkFailure.keychain(updateStatus) }
        } else if status != errSecSuccess { throw BarkFailure.keychain(status) }
    }
    fileprivate static func remove() throws {
        let status = SecItemDelete(keychain as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw BarkFailure.keychain(status) }
    }
    fileprivate static func send(_ config: BarkConfiguration, body: String) async throws {
        guard let url = URL(string: config.endpoint) else { throw BarkFailure.invalidConfiguration }
        var request = URLRequest(url: url); request.httpMethod = "POST"; request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["device_key": config.deviceKey, "title": "IPA Signer", "body": body, "group": "IPA Signer"])
        let configuration = URLSessionConfiguration.ephemeral; configuration.httpShouldSetCookies = false; configuration.httpCookieAcceptPolicy = .never
        let session = URLSession(configuration: configuration, delegate: BarkNoRedirect(), delegateQueue: nil); defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url == url, data.count < 65536,
              let result = try? JSONDecoder().decode(BarkReceipt.self, from: data), result.code == 200 else { throw BarkFailure.rejected }
    }
    private struct BarkReceipt: Decodable { let code: Int }
    static func wantsForeground() -> Bool { (try? load())?.foregroundEvents == true }
    static func notifyForeground(count: Int) async {
        guard count > 0 else { return }
        do { if let config = try load(), config.foregroundEvents { try await send(config, body: "有 \(count) 项签名任务已结束，请在 IPA Signer 查看。") } } catch { /* no credential or endpoint logging; test explicitly in Settings */ }
    }
}

@MainActor struct BarkNotificationsView: View {
    @Environment(\.scenePhase) private var phase
    @State private var address = ""
    @State private var savedConfiguration: BarkConfiguration?
    @State private var storageReadable = false
    @State private var confirmClear = false
    @State private var showAddress = false
    @State private var foreground = false
    @State private var busy = false
    @State private var message: String?
    private var hasChanges: Bool {
        if address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return savedConfiguration != nil || foreground
        }
        guard let draft = try? parsedConfiguration() else { return true }
        return draft != savedConfiguration
    }
    var body: some View {
        Form {
            Section("Bark API") {
                LabeledContent("配置状态", value: !storageReadable ? "钥匙串读取失败" : (hasChanges ? "有未保存修改" : (savedConfiguration == nil ? "未配置" : "已保存")))
                Group {
                    if showAddress { TextField("https://bark.example.com/设备Key", text: $address).keyboardType(.URL) }
                    else { SecureField("完整 Bark API 地址", text: $address) }
                }.textInputAutocapitalization(.never).autocorrectionDisabled().disabled(busy)
                Toggle("显示完整地址", isOn: $showAddress)
                Text("从 Bark 复制含设备 Key 的 HTTPS 地址；无需另填设备号。保存时自动转换为 /push 接口。") .font(.caption).foregroundStyle(.secondary)
                Toggle("服务器未启用 Bark 时前台补充通知", isOn: $foreground).disabled(busy)
                Button { save() } label: { SignerActionLabel(title: "保存配置", icon: "ActionSave") }.disabled(busy || !storageReadable || !hasChanges)
                Button { Task { await test() } } label: { SignerActionLabel(title: hasChanges ? "测试当前草稿（不保存）" : "发送测试通知", icon: "ActionBell") }.disabled(busy || !storageReadable || address.isEmpty)
                if hasChanges && storageReadable { Button("恢复已保存配置") { restoreSaved(); message = "已恢复已保存配置。" }.disabled(busy) }
                Button(role: .destructive) { confirmClear = true } label: { SignerActionLabel(title: "清除已保存配置", icon: "ActionDelete") }.disabled(busy || !storageReadable || savedConfiguration == nil)
                if busy { ProgressView() }
                if let message { Text(message).font(.caption).foregroundStyle(.secondary) }
            }
            Section("说明") {
                Text("使用独立 Bark 接收 App。当前支持测试及 IPA Signer 前台同步发现的任务结束事件；服务器后台队列由管理员独立配置；检测到后台 Bark 已启用或状态未知时，本机不再重复推送。Key 仅保存在本机钥匙串，通知不含 IPA、安装令牌、证书或密码。") .font(.footnote).foregroundStyle(.secondary)
            }
        }.navigationTitle("Bark 通知").onAppear { load() }
            .onChange(of: phase) { value in if value != .active { showAddress = false; confirmClear = false } }
            .onDisappear { address = ""; savedConfiguration = nil; showAddress = false; confirmClear = false }
            .confirmationDialog("清除本机已保存的 Bark 配置？", isPresented: $confirmClear, titleVisibility: .visible) {
                Button("确认清除", role: .destructive) { clear() }
                Button("取消", role: .cancel) { }
            } message: { Text("仅清除本机钥匙串配置，不影响服务器 Bark 设置。") }
    }
    private func restoreSaved() {
        address = savedConfiguration.flatMap { BarkEndpoint.fullAddress(endpoint: $0.endpoint, key: $0.deviceKey) } ?? ""
        foreground = savedConfiguration?.foregroundEvents ?? false
        showAddress = false
    }
    private func load() {
        do { savedConfiguration = try BarkNotifications.load(); storageReadable = true; restoreSaved() }
        catch { savedConfiguration = nil; storageReadable = false; restoreSaved(); message = "Bark 配置无法读取，请重新打开页面。" }
    }
    private func parsedConfiguration() throws -> BarkConfiguration {
        let parsed = try BarkEndpoint.parse(address)
        return try BarkNotifications.validated(parsed.endpoint, key: parsed.deviceKey, foreground: foreground)
    }
    private func save() {
        do {
            guard storageReadable, !busy, phase == .active else { return }
            let config = try parsedConfiguration()
            try BarkNotifications.save(config); savedConfiguration = config; restoreSaved(); message = "已保存至钥匙串。"
        }
        catch let error as BarkEndpoint.Failure { message = error.localizedDescription }
        catch let error as BarkFailure { message = error.localizedDescription }
        catch { message = "配置保存失败，未更改既有配置。" }
    }
    private func clear() {
        do {
            guard storageReadable, !busy, phase == .active else { return }
            try BarkNotifications.remove(); savedConfiguration = nil; restoreSaved(); message = "已清除。"
        }
        catch { message = "清除失败。" }
    }
    private func test() async {
        guard storageReadable, !busy, phase == .active else { return }
        busy = true; defer { busy = false }
        do {
            let config = try parsedConfiguration()
            let draft = config != savedConfiguration
            try await BarkNotifications.send(config, body: "Bark 通知测试")
            message = draft ? "草稿测试请求已获 API 确认，未保存；请核对手机实际收件。" : "Bark API 已确认接受请求，请核对手机实际收件。"
        }
        catch { message = "Bark 测试失败，请检查服务器、Key 与网络。" }
    }
}
