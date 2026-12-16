import SwiftUI
import UIKit
import UserNotifications

/// Local event notices are opt-in. Fixed messages never include credentials,
/// app identities, file names, installation links or raw provider exceptions.
enum LocalOperationNotices {
    static let preferenceKey = "ipaSigner.local.operationNotices.v1"
    enum Event: String, Sendable {
        case signingPrepared, signingUnfinished, installObserved, installUnconfirmed
        var message: String {
            switch self {
            case .signingPrepared: return "本机签名产物已生成；请继续核对安装结果。"
            case .signingUnfinished: return "本机签名未完成，请打开应用查看。"
            case .installObserved: return "已取得设备安装回读；尚未验证应用运行。"
            case .installUnconfirmed: return "本机安装未完成或结果待核对，请查看安装记录。"
            }
        }
    }
    @MainActor static func post(_ event: Event) async {
        guard UserDefaults.standard.bool(forKey: preferenceKey) else { return }
        let center = UNUserNotificationCenter.current()
        let status = await center.notificationSettings().authorizationStatus
        guard [.authorized, .provisional, .ephemeral].contains(status),
              UserDefaults.standard.bool(forKey: preferenceKey) else { return }
        let content = UNMutableNotificationContent()
        content.title = "IPA Signer"; content.body = event.message; content.sound = .default
        try? await center.add(UNNotificationRequest(identifier: "local.operation." + UUID().uuidString,
                                                    content: content, trigger: nil))
    }
}

/// Retained for the app lifetime. iOS decides whether the system displays a
/// banner or sound based on the actual authorization and user Focus settings.
final class SignerNotificationPresentation: NSObject, UNUserNotificationCenterDelegate {
    static let shared = SignerNotificationPresentation()
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }
}

@MainActor struct NotificationHubView: View {
    let standalone: Bool
    @ObservedObject var client: MobileAPIClient
    @ObservedObject var vault: DocumentVault
    @AppStorage(LocalOperationNotices.preferenceKey) private var localEvents = false
    @State private var permission = "待读取"
    @State private var pendingCategories: [NoticeCategory] = []
    private var pendingCount: Int { pendingCategories.count }
    private var visiblePendingCount: Int { pendingCategories.filter { category.includes($0) }.count }
    @State private var delivered: [Receipt] = []
    @State private var busy = false
    @State private var message: String?
    @State private var confirmClear = false
    @State private var category: NoticeCategory = .all
    @State private var clearIDs: [String] = []
    @State private var refreshEpoch = UUID()
    private var visibleReceipts: [Receipt] { delivered.filter { category.includes($0.category) } }
    @Environment(\.scenePhase) private var scenePhase
    private struct Receipt: Identifiable {
        let id: String
        let date: Date
        let category: NoticeCategory
        var title: String { category.label }
    }

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 12) {
                    Label("NOTIFICATIONS", systemImage: "bell.badge.fill").font(.caption.weight(.semibold)).tracking(1.3)
                    Text("通知中心").font(.title2.bold())
                    Text("签名、安装及授权到期提醒").font(.subheadline).foregroundStyle(.secondary)
                    HStack {
                        SignerMetric(title: "待送达", value: String(pendingCount))
                        SignerMetric(title: "系统通知", value: permission)
                    }
                }.padding(18).signerHero().listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0)).listRowBackground(Color.clear)
            }
            Section("本机通知") {
                Toggle("本机签名及安装结果", isOn: $localEvents)
                Button(signerTitle: "申请系统通知权限") { Task { await authorize() } }.disabled(busy)
                Button(signerTitle: "发送本机测试通知") { Task { await test() } }.disabled(busy)
                Button(signerTitle: "打开系统设置") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                }
                NavigationLink("应用续期与到期提醒") { LocalFreeRenewalView(vault: vault) }
                Text("本机事件默认关闭。安装回读与实际应用启动是不同的结果；系统是否显示横幅由通知权限、专注模式等设置决定。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("远程服务") {
                NavigationLink { MobilePushSettingsView(client: client) } label: {
                    SignerSettingsRow(title: "APNs 及服务器通知", symbol: "bell.badge", color: .blue,
                                      value: standalone ? "联网服务" : nil)
                }.disabled(standalone)
                NavigationLink { BarkNotificationsView() } label: {
                    SignerSettingsRow(title: "Bark API", symbol: "paperplane.fill", color: .teal)
                }
                if standalone { Text("切换到联网模式可管理对应服务器的 APNs 订阅；已有订阅不会因切换模式自动取消。") .font(.caption).foregroundStyle(.secondary) }
            }
            Section("系统已送达通知") {
                Picker("通知分类", selection: $category) {
                    ForEach(NoticeCategory.allCases) { item in
                        Text("\(item.label) (\(delivered.filter { item.includes($0.category) }.count))").tag(item)
                    }
                }
                LabeledContent("已送达 · 当前分类", value: "\(visibleReceipts.count) / \(delivered.count)")
                LabeledContent("待送达 · 当前分类", value: "\(visiblePendingCount) / \(pendingCount)")
                if visibleReceipts.isEmpty { Text("当前分类没有系统保留的通知。") .foregroundStyle(.secondary) }
                ForEach(visibleReceipts) { receipt in
                    HStack {
                        Label(receipt.title, systemImage: "bell")
                        Spacer()
                        Text(receipt.date.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                    }
                }
                if !visibleReceipts.isEmpty {
                    Button(signerTitle: "清除当前显示的通知", role: .destructive) {
                        clearIDs = visibleReceipts.map(\.id); confirmClear = true
                    }.disabled(busy)
                }
                Text("这里仅读取 iOS 仍保留的本应用通知；不代表完整投递历史。不保存推送载荷，不清除未送达的续期提醒。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let message { Section { Text(message).font(.caption).foregroundStyle(.secondary) } }
        }.listStyle(.insetGrouped).navigationTitle("通知中心")
            .task { await refresh() }.refreshable { await refresh() }
            .onChange(of: scenePhase) { phase in if phase == .active { Task { await refresh() } } }
            .confirmationDialog("清除已选的 \(clearIDs.count) 条已送达通知？", isPresented: $confirmClear, titleVisibility: .visible) {
                Button("清除", role: .destructive) {
                    let ids = clearIDs; clearIDs = []
                    UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids)
                    Task { await refresh() }
                }
                Button("取消", role: .cancel) { clearIDs = [] }
            } message: { Text("只清除确认时选中的已送达通知，不影响其他分类和待送达提醒。") }
    }
    private func refresh() async {
        let center = UNUserNotificationCenter.current()
        let epoch = UUID(); refreshEpoch = epoch
        let status = await center.notificationSettings().authorizationStatus
        let pending = await center.pendingNotificationRequests()
        let notifications = await center.deliveredNotifications()
        guard refreshEpoch == epoch, !Task.isCancelled else { return }
        switch status {
        case .authorized: permission = "已授权"
        case .provisional, .ephemeral: permission = "临时授权"
        case .denied: permission = "未授权"
        case .notDetermined: permission = "待授权"
        @unknown default: permission = "未知"
        }
        pendingCategories = pending.map { request in
            NoticeCategory.classify(id: request.identifier, remote: request.trigger is UNPushNotificationTrigger)
        }
        delivered = notifications.sorted { $0.date > $1.date }.map { item in
            let id = item.request.identifier
            let category = NoticeCategory.classify(id: id, remote: item.request.trigger is UNPushNotificationTrigger)
            return Receipt(id: id, date: item.date, category: category)
        }
    }
    private func authorize() async {
        guard !busy else { return }; busy = true; defer { busy = false }
        do {
            let allowed = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
            message = allowed ? "已取得系统通知授权。" : "通知权限未开启，请检查系统设置。"
        } catch { message = "无法申请系统通知权限。" }
        await refresh()
    }
    private func test() async {
        guard !busy else { return }; busy = true; defer { busy = false }
        do {
            let center = UNUserNotificationCenter.current()
            guard try await center.requestAuthorization(options: [.alert, .sound]) else {
                message = "通知权限未开启。"; await refresh(); return
            }
            let content = UNMutableNotificationContent(); content.title = "IPA Signer"; content.body = "本机通知测试"; content.sound = .default
            try await center.add(UNNotificationRequest(identifier: "local.test." + UUID().uuidString, content: content,
                                                       trigger: UNTimeIntervalNotificationTrigger(timeInterval: 5, repeats: false)))
            message = "已安排测试通知，请核对实际送达。"
        } catch { message = "测试通知安排失败。" }
        await refresh()
    }
}
