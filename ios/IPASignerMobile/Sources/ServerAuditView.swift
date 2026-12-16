import Foundation
import SwiftUI

struct ServerAuditPage: Decodable {
    struct Event: Decodable, Identifiable {
        let seq: Int64; let at: Int64; let action: String; let outcome: String
        let object_id: String?; let http_status: Int?
        var id: Int64 { seq }
    }
    let schema: Int; let events: [Event]; let next_before: Int64?; let retention: Int
}
struct ServerAuditView: View {
    @ObservedObject var client: MobileAPIClient
    let sourceEpoch: UUID
    @State private var events: [ServerAuditPage.Event] = []
    @State private var before: Int64?
    @State private var filter = ""
    @State private var query = ""
    @State private var outcome = ""
    private var outcomes: [String] { Array(Set(events.map(\.outcome))).sorted() }
    private var visibleEvents: [ServerAuditPage.Event] {
        events.filter { event in (outcome.isEmpty || event.outcome == outcome) && RecordSearch.matches(query, fields: [event.action, filters.first(where: { $0.0 == event.action })?.1 ?? "", event.outcome, event.object_id ?? "", event.http_status.map { String($0) } ?? ""]) }
    }
    @State private var busy = false
    @State private var message: String?
    private var current: Bool { sourceEpoch == client.signingSessionEpoch && client.catalog != nil }
    private let filters = [("","全部"),("LOGIN","登录"),("PASSWORD_CHANGE","修改密码"),("TOTP_ENABLE","启用 2FA"),("TOTP_DISABLE","关闭 2FA"),("PROFILE_RETIRE","删除配置"),("IPA_DELETE","删除 IPA"),("SIGN_REQUEST","签名请求"),("SIGN_STATE","任务状态"),("RENEWAL_CREATE","续签计划")]
    var body: some View {
        List {
            Section("筛选") {
                Picker("操作类型", selection: $filter) { ForEach(filters, id: \.0) { row in Text(row.1).tag(row.0) } }.disabled(busy)
                Picker("结果（已加载）", selection: $outcome) {
                    Text("全部").tag("")
                    ForEach(outcomes, id: \.self) { value in Text(value).tag(value) }
                }
                LabeledContent("筛选结果", value: "\(visibleEvents.count) / \(events.count)")
                Button("清除本地筛选") { query = ""; outcome = "" }.disabled(query.isEmpty && outcome.isEmpty)
                Text("审计记录不包含凭据、设备、安装令牌或请求内容。HTTP_OK 仅代表响应成功；REDIRECT_UNCONFIRMED 不代表业务已提交。") .font(.caption).foregroundStyle(.secondary)
                if busy { ProgressView() }
                if let message { Text(message).font(.caption) }
            }
            Section("最近操作") {
                if !busy && visibleEvents.isEmpty { Text("当前已加载记录无匹配").font(.caption).foregroundStyle(.secondary) }
                ForEach(visibleEvents) { event in
                    VStack(alignment: .leading, spacing: 5) {
                        HStack { Text(filters.first(where: { $0.0 == event.action })?.1 ?? event.action).font(.headline); Spacer(); Text(event.outcome).font(.caption2).foregroundStyle(.secondary) }
                        Text(Date(timeIntervalSince1970: Double(event.at)).formatted(date: .abbreviated, time: .shortened)).font(.caption)
                        if let id = event.object_id { Text(String(id.prefix(12))).font(.caption2).foregroundStyle(.secondary) }
                    }
                }
                if before != nil { Button { Task { await load(more: true) } } label: { SignerActionLabel(title: "更早记录", icon: "ActionRefresh") }.disabled(busy) }
            }
        }.navigationTitle("操作审计").searchable(text: $query, prompt: "操作、结果、对象 ID、HTTP 状态").disabled(!current)
         .task(id: filter) { await load(more: false) }.refreshable { await load(more: false) }
         .onChange(of: client.signingSessionEpoch) { _ in events = []; before = nil; message = nil; query = ""; outcome = "" }
    }
    @MainActor private func load(more: Bool) async {
        guard current, !busy else { return }; busy = true; defer { busy = false }
        let selected = filter
        if !more { events = []; before = nil; outcome = "" }
        do {
            let page = try await client.operationAudit(before: more ? before : nil, action: selected, expectedEpoch: sourceEpoch)
            guard current, selected == filter, !Task.isCancelled else { return }
            events = RecordSearch.appendUnique(events, page.events); before = page.next_before; message = nil
        } catch { if current, !Task.isCancelled { message = error.localizedDescription } }
    }
}
