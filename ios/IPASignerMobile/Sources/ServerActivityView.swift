import SwiftUI
import UserNotifications

struct ServerActivityView: View {
    @ObservedObject var client: MobileAPIClient
    @ObservedObject var vault: DocumentVault
    let sourceEpoch: UUID
    private var currentSession: Bool { sourceEpoch == client.signingSessionEpoch && client.catalog != nil }
    @Environment(\.scenePhase) private var phase
    @State private var items: [ServerActivityItem] = []
    @State private var epoch: UUID?
    @State private var busy = false
    @State private var notices = false
    @State private var loaded = false
    @State private var message: String?
    @State private var query = ""
    @State private var statusFilter = ""
    private var visibleItems: [ServerActivityItem] {
        items.filter { RecordSearch.matchesStatus($0.status, selected: statusFilter) &&
            RecordSearch.matches(query, fields: [$0.title, $0.version, $0.id, $0.app_id, $0.status]) }
    }
    var body: some View {
        List {
            if !currentSession { Text("请登录当前服务器后查看签名活动。") } else {
            Section("服务器活动") {
                Text("最近 50 项已结束或待审核的签名任务，包含 Web 和 App 发起的任务。前台刷新提醒不等于后台推送。") .font(.caption)
                Button(signerTitle: "启用前台完成提醒") { Task { await enableNotices() } }.disabled(notices || busy)
                Button(signerTitle: "刷新") { Task { await load() } }.disabled(busy)
                if let message { Text(message).font(.caption) }
            }
            Section("任务筛选 · 最近 50 项") {
                Picker("状态", selection: $statusFilter) {
                    Text("全部").tag("")
                    Text("成功").tag("succeeded")
                    Text("失败").tag("failed")
                    Text("待审核").tag("pending_review")
                    Text("已取消").tag("cancelled")
                }
                LabeledContent("筛选结果", value: "\(visibleItems.count) / \(items.count)")
                Button("清除筛选") { query = ""; statusFilter = "" }.disabled(query.isEmpty && statusFilter.isEmpty)
            }
            if busy && !loaded { ProgressView("正在同步签名活动…") }
            if loaded && items.isEmpty { Label("暂无签名活动",systemImage:"clock").foregroundStyle(.secondary) }
            if loaded && !items.isEmpty && visibleItems.isEmpty { Label("当前筛选无匹配任务", systemImage:"magnifyingglass").foregroundStyle(.secondary) }
            ForEach(visibleItems) { item in
                VStack(alignment:.leading, spacing:10) {
                    HStack(alignment:.top) {
                        VStack(alignment:.leading, spacing:4) {
                            Text(item.title).font(.headline)
                            Text("v" + item.version).font(.subheadline).foregroundStyle(.secondary)
                        }
                        Spacer(minLength:4)
                        SigningStatusChip(status:item.status)
                    }
                    Text(item.finished_at).font(.caption).foregroundStyle(.secondary)
                    NavigationLink {
                        NativeJobDetailView(summary: JobDetailSummary(id: item.id, title: item.title, bundleId: nil,
                            status: item.status, createdAt: nil, finishedAt: item.finished_at),
                            client: client, vault: vault, sourceEpoch: sourceEpoch)
                    } label: { SignerActionLabel(title: "查看任务详情", systemImage: "doc.text.magnifyingglass") }
                    .disabled(busy || epoch != client.signingSessionEpoch)
                    if item.status == "succeeded" {
                        HStack(spacing:10) {
                            Button { Task { await retrieve(item.id) } } label: { SignerActionLabel(title: "复制至单机库", systemImage: "arrow.down.to.line") }.buttonStyle(.bordered)
                            ServerInstallButton(client: client, jobID: item.id, title: item.title,
                                version: "v"+item.version, sourceEpoch: sourceEpoch, blocked: busy)
                        }.disabled(busy || epoch != client.signingSessionEpoch)
                    }
                }.padding(.vertical,6)
            }
            }
        }.navigationTitle("签名活动").searchable(text: $query, prompt: "应用名、版本、任务 ID")
        .task(id: currentSession) { await load() }.refreshable { await load() }
        .onChange(of:client.signingSessionEpoch) { _ in items = []; loaded = false; notices = false; message = nil; query = ""; statusFilter = "" }
        .onChange(of:phase) { value in if value == .active { Task { await load() } } }
    }
    @MainActor private func enableNotices() async {
        guard currentSession else { return }
        let granted = (try? await UNUserNotificationCenter.current().requestAuthorization(options:[.alert,.sound])) ?? false
        guard currentSession, !Task.isCancelled else { return }
        notices = granted
        if !granted { message = "系统通知未授权。" }
    }
    @MainActor private func load() async {
        guard currentSession, !busy else { return }; busy = true; defer { busy = false }
        let current = client.signingSessionEpoch
        if epoch != current { epoch = current; items = []; notices = false; loaded = false }
        do {
            let next = try await client.serverActivity(); guard currentSession, current == client.signingSessionEpoch, !Task.isCancelled else { return }
            let previous = Set(items.map(\.noticeKey))
            let count = next.filter { !previous.contains($0.noticeKey) && ["succeeded","failed"].contains($0.status) }.count
            if loaded && count > 0 {
                message = "有 \(count) 项任务更新。"
                if notices {
                    let content = UNMutableNotificationContent(); content.title = "IPA Signer"; content.body = "有 \(count) 项服务器签名任务更新。"; content.sound = .default
                    try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier:UUID().uuidString,content:content,trigger:nil))
                }
            }
            guard currentSession, !Task.isCancelled else { return }
            items = next; loaded = true
        } catch { if currentSession, !Task.isCancelled { message = error.localizedDescription } }
    }
    @MainActor private func retrieve(_ id: String) async {
        guard currentSession, !busy, epoch == client.signingSessionEpoch else { return }; busy = true; defer { busy = false }
        do {
            let file = try await client.retrieveArtifact(kind:.signed,id:id,vault:vault)
            if currentSession { message = "已取回：" + file.lastPathComponent }
        } catch { if currentSession { message = error.localizedDescription } }
    }
}
