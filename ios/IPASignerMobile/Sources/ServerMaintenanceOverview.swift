import Foundation
import SwiftUI

struct ServerProfileHealth: Decodable {
    struct Component: Decodable, Identifiable {
        let id: String; let expiration: String?; let status: String; let certificate_match: String
    }
    let schema: Int; let profile_id: String; let certificate_status: String
    let certificate_expires_at: String?; let components: [Component]; let revocation: String; let authority: String
    static func label(_ code: String) -> String {
        switch code {
        case "TIME_VALID": return "有效期内"
        case "EXPIRED": return "已过期"
        case "NOT_YET_VALID": return "尚未生效"
        case "PASSWORD_REQUIRED": return "未保存 P12 密码"
        case "MATCH": return "证书匹配"
        case "MISMATCH": return "证书不匹配"
        case "UNREADABLE": return "读取失败"
        default: return "未核验"
        }
    }
}
struct RenewalBatchTarget: Codable, Hashable {
    let app_id: String; let profile_id: String
}
struct RenewalBatchReceipt: Decodable {
    struct Plan: Decodable { let id: String; let app_id: String; let profile_id: String }
    let plans: [Plan]
    func matches(_ targets: [RenewalBatchTarget]) -> Bool {
        plans.count == targets.count && Set(plans.map(\.id)).count == plans.count &&
        plans.allSatisfy { ServerSyncPolicy.validID($0.id) } &&
        Set(plans.map { RenewalBatchTarget(app_id: $0.app_id, profile_id: $0.profile_id) }) == Set(targets)
    }
}

struct ServerBatchRenewalView: View {
    @ObservedObject var client: MobileAPIClient
    let sourceEpoch: UUID
    @State private var items: [ServerLibraryItem] = []
    @State private var cursor: String?
    @State private var selected = Set<String>()
    @State private var reviewed: [Reviewed] = []
    @State private var due = Date().addingTimeInterval(86400)
    @State private var busy = false
    @State private var message: String?
    @State private var confirm = false
    @State private var uncertain = false
    @State private var pendingTargets: [RenewalBatchTarget] = []
    @State private var pendingDue: Int64?
    private struct Reviewed: Identifiable {
        let target: RenewalBatchTarget; let title: String; let profile: String; let expiry: String
        var id: String { target.app_id }
    }
    private var current: Bool { sourceEpoch == client.signingSessionEpoch && client.catalog != nil }
    var body: some View {
        List {
            Section("计划设置") {
                Text("仅支持具有专用自动匹配方案的 IPA；到期后服务器按现有授权重新签名，不代表已经安装或 Apple 已续期。最多 10 项，一次提交。") .font(.caption).foregroundStyle(.secondary)
                DatePicker("计划执行时间", selection: $due, in: Date().addingTimeInterval(120)...Date().addingTimeInterval(365 * 86400)).disabled(busy || uncertain)
                if let message { Text(message).font(.caption) }
                if busy { ProgressView() }
                if uncertain { Button { Task { await refreshUncertain() } } label: { SignerActionLabel(title: "重新核对服务器计划", icon: "ActionRefresh") }.disabled(busy) }
            }
            Section("选择原始 IPA · \(selected.count)/10") {
                ForEach(items) { item in
                    Button { toggle(item.id) } label: {
                        HStack { SignerGlyph(icon: selected.contains(item.id) ? "ActionCheck" : "ActionAdd"); VStack(alignment: .leading) { Text(item.title + " · v" + item.version); Text(item.bundle_id).font(.caption).foregroundStyle(.secondary) }; Spacer() }
                    }.disabled(busy || uncertain || (selected.count >= 10 && !selected.contains(item.id)))
                }
                if cursor != nil { Button { Task { await load(more: true) } } label: { SignerActionLabel(title: "加载更多", icon: "ActionRefresh") }.disabled(busy || uncertain) }
            }
            Section("审核及提交") {
                Button { Task { await review() } } label: { SignerActionLabel(title: "核对自动匹配及现有计划", icon: "ActionRefresh") }.disabled(selected.isEmpty || busy || uncertain)
                ForEach(reviewed) { row in
                    VStack(alignment: .leading) { Text(row.title); Text(row.profile + " · " + row.expiry).font(.caption).foregroundStyle(.secondary) }
                }
                Button { confirm = true } label: { SignerActionLabel(title: "创建 \(reviewed.count) 项续签计划", systemImage: "checkmark.shield.fill") }.buttonStyle(.borderedProminent).disabled(busy || uncertain || reviewed.isEmpty || reviewed.count != selected.count)
            }
        }.disabled(!current).navigationTitle("批量续签计划")
         .task { await load(more: false) }
         .onChange(of: due) { _ in reviewed = [] }
         .onChange(of: client.signingSessionEpoch) { _ in items = []; selected = []; reviewed = []; confirm = false; pendingTargets = []; pendingDue = nil; uncertain = true }
         .confirmationDialog("确认按所示时间创建计划？", isPresented: $confirm) { Button("确认创建") { Task { await submit() } } }
    }
    private func toggle(_ id: String) { reviewed = []; if selected.contains(id) { selected.remove(id) } else if selected.count < 10 { selected.insert(id) } }
    @MainActor private func load(more: Bool) async {
        guard current, !busy else { return }; busy = true; defer { busy = false }
        do {
            let page = try await client.syncLibrary(kind: .original, after: more ? cursor : nil)
            guard current else { return }
            if !more { items = []; selected = []; reviewed = [] }
            let known = Set(items.map(\.id)); items.append(contentsOf: page.items.filter { !known.contains($0.id) }); cursor = page.next_cursor
        } catch { if current { message = error.localizedDescription } }
    }
    @MainActor private func review() async {
        guard current, !busy, !uncertain else { return }; busy = true; reviewed = []; defer { busy = false }
        do {
            var next: [Reviewed] = []
            for item in items where selected.contains(item.id) {
                guard current, !Task.isCancelled else { return }
                let plans = try await client.serverRenewals(appID: item.id)
                guard current, plans.enabled, !plans.plans.contains(where: { ["scheduled","dispatching","unknown"].contains($0.state) }) else { message = "已有活动计划或服务器续签未启用：" + item.title; return }
                let plan = try await client.syncPlan(appID: item.id)
                guard current, plan.state == "AUTO_PROFILE_SELECTED", let profile = plan.profile else { message = "无法自动匹配：" + item.title; return }
                next.append(Reviewed(target: .init(app_id: item.id, profile_id: profile.id), title: item.title + " · v" + item.version, profile: profile.name, expiry: ProfileExpiryLabel.label(profile.expiration)))
            }
            guard current, next.count == selected.count else { return }; reviewed = next; message = nil
        } catch { if current { message = error.localizedDescription } }
    }
    @MainActor private func submit() async {
        guard current, !busy, !uncertain, !reviewed.isEmpty, reviewed.count == selected.count else { return }; busy = true; defer { busy = false }
        let targets = reviewed.map(\.target); let when = due
        pendingTargets = targets; pendingDue = Int64(when.timeIntervalSince1970)
        do {
            let receipt = try await client.scheduleRenewalBatch(targets: targets, due: when, expectedEpoch: sourceEpoch)
            guard current else { return }; message = "已确认创建 \(receipt.plans.count) 项计划。"; selected = []; reviewed = []; pendingTargets = []; pendingDue = nil
        } catch { if current { uncertain = true; reviewed = []; message = "创建结果未确认；请先核对计划，不自动重试。" } }
    }
    @MainActor private func refreshUncertain() async {
        guard current, !busy else { return }; busy = true; defer { busy = false }
        do {
            guard let when = pendingDue else { return }
            var matched = 0
            for target in pendingTargets {
                let list = try await client.serverRenewals(appID: target.app_id); guard current else { return }
                if list.plans.contains(where: { $0.profile_id == target.profile_id && $0.due_at == when }) { matched += 1 }
            }
            guard current else { return }; message = "已找到 \(matched)/\(pendingTargets.count) 项相同日期和配置的记录。未找到不代表提交失败；请按应用详情核对。"; uncertain = false; selected = []; reviewed = []; pendingTargets = []; pendingDue = nil
        } catch { if current { message = "核对失败，请稍后再查询。" } }
    }
}
