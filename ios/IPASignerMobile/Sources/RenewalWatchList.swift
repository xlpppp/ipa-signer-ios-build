import Foundation
import SwiftUI
import UserNotifications

/// Local review plans only. Labels are user-chosen aliases, not login credentials.
/// Notification content deliberately excludes account, bundle and device identifiers.
struct RenewalWatch: Codable, Identifiable, Equatable {
    let id: UUID
    let alias: String
    let due: Date

    var notificationID: String { "ipa-signer.review." + id.uuidString }

    static func make(alias: String, due: Date, now: Date = Date()) throws -> RenewalWatch {
        let label = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        guard label.range(of: "^[A-Za-z0-9_-]{1,48}$", options: .regularExpression) != nil,
              due.timeIntervalSince(now) >= 60,
              due.timeIntervalSince(now) <= 366 * 86400 else {
            throw Failure.invalidPlan
        }
        return RenewalWatch(id: UUID(), alias: label, due: due)
    }

    enum Failure: LocalizedError {
        case invalidPlan, limit, denied, damagedStore
        var errorDescription: String? {
            switch self {
            case .invalidPlan: return "使用 1–48 位字母、数字或下划线/连字符作为别名，时间须在未来一年内。"
            case .limit: return "最多保留 32 条本地检查计划。"
            case .denied: return "通知权限未授权。"
            case .damagedStore: return "本地计划数据无法读取，请勿覆盖原记录。"
            }
        }
    }
}

struct RenewalWatchList: View {
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("ipa-signer.renewal-watches.v1") private var saved = "[]"
    @State private var alias = ""
    @State private var due = Date().addingTimeInterval(86400)
    @State private var message: String?
    @State private var busy = false
    @State private var scheduled: Set<String> = []

    private var records: [RenewalWatch]? {
        guard let items = try? JSONDecoder().decode([RenewalWatch].self, from: Data(saved.utf8)),
              items.count <= 32, Set(items.map(\.id)).count == items.count else { return nil }
        return items.sorted { $0.due < $1.due }
    }

    var body: some View {
        Section("多账户续签检查计划") {
            Text("本地检查提醒，非自动 Apple 登录或签名任务。")
                .font(.caption).foregroundStyle(.secondary)
            if let records {
                ForEach(records) { entry in
                    VStack(alignment: .leading, spacing: 5) {
                        Text(entry.alias).font(.headline)
                        Text(entry.due.formatted(date: .abbreviated, time: .shortened)).font(.caption)
                        Text(entry.due <= Date() ? "已到检查时间" : (scheduled.contains(entry.notificationID) ? "已安排通知" : "通知未安排"))
                            .font(.caption).foregroundStyle(.secondary)
                        Button(signerTitle: "移除计划", role: .destructive) { remove(entry) }.disabled(busy)
                    }
                }
                TextField("本地账户或应用别名", text: $alias)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                DatePicker("检查时间", selection: $due, in: Date()...Date().addingTimeInterval(366 * 86400))
                Button(signerTitle: "添加独立检查提醒") { Task { await add() } }
                    .disabled(busy || alias.isEmpty || records.count >= 32)
            } else {
                Text(RenewalWatch.Failure.damagedStore.localizedDescription).foregroundStyle(.orange)
            }
            if let message { Text(message).font(.caption).foregroundStyle(.secondary) }
        }
        .task { await refresh() }
        .onChange(of: scenePhase) { phase in
            if phase == .active { Task { await refresh() } }
        }
    }

    @MainActor private func refresh() async {
        let pending = await UNUserNotificationCenter.current().pendingNotificationRequests()
        scheduled = Set(pending.map(\.identifier))
    }

    private func encode(_ items: [RenewalWatch]) throws -> String {
        String(decoding: try JSONEncoder().encode(items), as: UTF8.self)
    }

    @MainActor private func add() async {
        guard !busy else { return }
        busy = true; defer { busy = false }
        do {
            guard let old = records else { throw RenewalWatch.Failure.damagedStore }
            guard old.count < 32 else { throw RenewalWatch.Failure.limit }
            let entry = try RenewalWatch.make(alias: alias, due: due)
            let next = try encode(old + [entry])
            let center = UNUserNotificationCenter.current()
            guard try await center.requestAuthorization(options: [.alert, .sound]) else { throw RenewalWatch.Failure.denied }
            guard records == old else { throw RenewalWatch.Failure.damagedStore }
            let interval = entry.due.timeIntervalSinceNow
            guard interval >= 1 else { throw RenewalWatch.Failure.invalidPlan }
            let content = UNMutableNotificationContent()
            content.title = "IPA Signer"
            content.body = "签名授权检查到期，请打开应用核对状态。"
            try await center.add(UNNotificationRequest(identifier: entry.notificationID, content: content,
                trigger: UNTimeIntervalNotificationTrigger(timeInterval: interval, repeats: false)))
            guard records == old else {
                center.removePendingNotificationRequests(withIdentifiers: [entry.notificationID])
                throw RenewalWatch.Failure.damagedStore
            }
            saved = next; alias = ""; message = "已添加检查计划。"
            await refresh()
        } catch { message = error.localizedDescription }
    }

    @MainActor private func remove(_ entry: RenewalWatch) {
        guard !busy, let old = records, old.contains(entry),
              let next = try? encode(old.filter { $0.id != entry.id }) else { return }
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [entry.notificationID])
        center.removeDeliveredNotifications(withIdentifiers: [entry.notificationID])
        saved = next; scheduled.remove(entry.notificationID); message = "已移除检查计划。"
    }
}
