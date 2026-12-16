import SwiftUI
import UIKit
import UserNotifications

struct MobilePushStatus: Decodable {
    let ready: Bool
    let subscribed: Bool
}

/// APNs tokens live in memory only. The persisted preference and installation
/// ID are scoped to a server; switching modes does not revoke subscriptions.
@MainActor final class MobilePushCoordinator: ObservableObject {
    static let shared = MobilePushCoordinator()
    @Published private(set) var revision = UUID()
    @Published private(set) var registrationMessage: String?
    private var token: String?
    private var lastRegistration: [String: UUID] = [:]
    private var syncing = Set<String>()
    private let defaults = UserDefaults.standard
    private let prefix = "remotePush.enabled."

    func wanted(_ scope: String) -> Bool { defaults.bool(forKey: prefix + scope) }
    func deviceID(_ scope: String) -> String {
        let key = "remotePush.installation." + scope
        if let id = defaults.string(forKey: key), ServerSyncPolicy.validID(id) { return id }
        let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        defaults.set(id, forKey: key)
        return id
    }
    func registerAtLaunch() {
        if defaults.dictionaryRepresentation().keys.contains(where: { $0.hasPrefix(prefix) && defaults.bool(forKey: $0) }) {
            UIApplication.shared.registerForRemoteNotifications()
        }
    }
    func registered(_ data: Data) {
        let value = data.map { String(format: "%02x", $0) }.joined()
        guard !value.isEmpty else { return }
        token = value; lastRegistration = [:]; revision = UUID()
        registrationMessage = nil
    }
    func registrationFailed() { token = nil; lastRegistration = [:]; registrationMessage = "远程通知注册失败；请核对推送授权。签名及安装功能不受影响。" }

    func enable(client: MobileAPIClient) async throws {
        guard let scope = client.serverScope else { throw MobileAPIError.invalidServer }
        let epoch = client.signingSessionEpoch
        let status = try await client.pushStatus(deviceID: deviceID(scope))
        guard scope == client.serverScope, epoch == client.signingSessionEpoch else { throw MobileAPIError.invalidServer }
        guard status.ready else { registrationMessage = "服务器尚未配置 APNs，需启用 MOBILE_PUSH_ENABLED 并配置获授权的 APNs 密钥。"; return }
        let allowed = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
        guard allowed else { registrationMessage = "系统通知权限未开启。"; return }
        guard scope == client.serverScope, epoch == client.signingSessionEpoch else { throw MobileAPIError.invalidServer }
        defaults.set(true, forKey: prefix + scope)
        UIApplication.shared.registerForRemoteNotifications()
        lastRegistration.removeValue(forKey: scope)
        await sync(client: client)
    }
    func disable(client: MobileAPIClient) async throws {
        guard let scope = client.serverScope, !syncing.contains(scope) else { throw MobileAPIError.mutationInProgress }
        syncing.insert(scope); defer { syncing.remove(scope) }
        let epoch = client.signingSessionEpoch
        let result = try await client.updatePush(deviceID: deviceID(scope), token: nil)
        guard epoch == client.signingSessionEpoch, !result.subscribed else { throw MobileAPIError.invalidResponse }
        defaults.set(false, forKey: prefix + scope); lastRegistration.removeValue(forKey: scope)
        revision = UUID()
    }
    func sync(client: MobileAPIClient) async {
        guard let scope = client.serverScope, wanted(scope), let token, !syncing.contains(scope) else { return }
        let epoch = client.signingSessionEpoch
        guard lastRegistration[scope] != epoch else { return }
        syncing.insert(scope); defer { syncing.remove(scope) }
        do {
            let state = try await client.updatePush(deviceID: deviceID(scope), token: token)
            guard epoch == client.signingSessionEpoch, scope == client.serverScope, self.token == token else { return }
            if state.ready && state.subscribed { lastRegistration[scope] = epoch; registrationMessage = nil; revision = UUID() }
        } catch {
            if epoch == client.signingSessionEpoch { registrationMessage = "远程通知尚未同步；下次联网刷新时重试。" }
        }
    }
}

@MainActor struct MobilePushSettingsView: View {
    @ObservedObject var client: MobileAPIClient
    @ObservedObject private var push = MobilePushCoordinator.shared
    @State private var status: MobilePushStatus?
    @State private var serverBarkReady: Bool?
    @State private var message: String?
    @State private var busy = false
    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    Label("SERVER NOTIFICATIONS", systemImage: "bell.badge").font(.caption.weight(.semibold)).tracking(1.3)
                    Text("签名动态，及时送达").font(.title2.bold())
                    Text("签名完成、失败、待复核与描述文件到期提醒。无需 VPN，不在手机保存 IPA 或服务器证书。")
                        .font(.subheadline).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, alignment: .leading).padding(20).foregroundStyle(.primary)
                    .signerHero()
                    .listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 8, trailing: 0)).listRowBackground(Color.clear)
            }
            Section("当前服务器") {
                LabeledContent("推送服务", value: status.map { $0.ready ? "已配置" : "未配置" } ?? "待同步")
                LabeledContent("此设备", value: status?.subscribed == true ? "已订阅" : client.serverScope.map { push.wanted($0) ? "等待注册" : "未订阅" } ?? "未连接")
                Button { Task { await change(enable: true) } } label: { SignerActionLabel(title: "启用远程通知", systemImage: "bell.badge") }.disabled(busy || client.serverScope == nil || client.catalog == nil)
                if client.serverScope == nil || client.catalog == nil {
                    Text("需先连接服务器并完成原生登录、同步应用库，才能绑定此设备的推送订阅。") .font(.caption).foregroundStyle(.orange)
                }
                Button { Task { await change(enable: false) } } label: { SignerActionLabel(title: "关闭此服务器推送", systemImage: "bell.slash") }.disabled(busy || client.serverScope == nil)
                if busy { ProgressView("正在同步") }
                if let message { Text(message).font(.caption).foregroundStyle(.orange) }
                if let text = push.registrationMessage { Text(text).font(.caption).foregroundStyle(.secondary) }
            }
            Section("服务器 Bark 通知") {
                LabeledContent("后台推送", value: serverBarkReady.map { $0 ? "已配置" : "未配置" } ?? "待读取")
                Text("服务端后台 Bark 独立于 APNs，由服务器管理员启用并配置 API 和密钥文件。APP 关闭时也由服务器处理任务通知；实际送达需要测试。") .font(.caption).foregroundStyle(.secondary)
            }
            Section("系统通知") {
                Button(signerTitle: "申请本地通知权限") { Task { await requestLocal() } }.disabled(busy)
                Button(signerTitle: "发送本机测试通知") { Task { await testLocal() } }.disabled(busy)
                Button(signerTitle: "打开系统通知设置") { if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) } }
                NavigationLink("Bark 通知") { BarkNotificationsView() }
            }
            Section("数据与权限") {
                Text("推送内容不包含应用名称、证书信息或安装链接。服务器订阅独立保存；切换模式不会删除数据或取消订阅。若不希望接收服务器通知，请在此明确关闭。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }.navigationTitle("消息通知")
            .task(id: client.signingSessionEpoch) { await load() }
            .onChange(of: push.revision) { _ in Task { await push.sync(client: client); await load() } }
            .refreshable { await load() }
    }
    private func requestLocal() async {
        do { let allowed = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]); message = allowed ? "系统通知已授权。" : "系统通知未授权，请到系统设置开启。" }
        catch { message = "无法申请通知权限。" }
    }
    private func testLocal() async {
        do {
            guard try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) else { message = "系统通知未授权。"; return }
            let content = UNMutableNotificationContent(); content.title = "IPA Signer"; content.body = "本机通知测试"; content.sound = .default
            try await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: UNTimeIntervalNotificationTrigger(timeInterval: 5, repeats: false)))
            message = "已安排 5 秒后通知，返回主屏幕或锁屏核对。"
        } catch { message = "本机通知安排失败。" }
    }
    private func load() async {
        status = nil; serverBarkReady = nil
        guard let scope = client.serverScope, client.catalog != nil else { message = "请先登录服务器并同步应用库。"; return }
        let epoch = client.signingSessionEpoch
        do {
            let value = try await client.pushStatus(deviceID: push.deviceID(scope))
            guard scope == client.serverScope, epoch == client.signingSessionEpoch, !Task.isCancelled else { return }
            status = value
        } catch {
            guard scope == client.serverScope, epoch == client.signingSessionEpoch, !Task.isCancelled else { return }
            status = nil; message = "推送服务暂不可用，请检查登录及服务器版本。"
        }
        let bark = try? await client.barkStatus()
        if scope == client.serverScope, epoch == client.signingSessionEpoch, !Task.isCancelled { serverBarkReady = bark?.ready }
    }
    private func change(enable: Bool) async {
        guard !busy else { return }; busy = true; defer { busy = false }; message = nil
        do { if enable { try await push.enable(client: client) } else { try await push.disable(client: client) }; await load() }
        catch { message = error.localizedDescription }
    }
}
