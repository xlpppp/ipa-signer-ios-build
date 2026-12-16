import Foundation

/// Durable local record. No credentials, install tokens or private material.
struct ServerJobRecord: Codable, Identifiable, Equatable {
    let id: String
    let appID: String
    var profileID: String
    let created: Date
    var state: String
    var lastReceiptAt: Date? = nil
    var unresolved: Bool { state == "submission_unknown" }

    /// A lookup is a receipt for this exact submitted request, not a match by
    /// title, time or merely by the original IPA. Unknown status stays unknown.
    func acceptsReceipt(id: String, appID: String, profileID: String, status: String) -> Bool {
        self.id == id && self.appID == appID && self.profileID == profileID &&
        ["queued", "running", "pending_review", "succeeded", "failed", "cancelled", "interrupted"].contains(status)
    }
}

struct ServerJobJournal {
    let file: URL
    static func records(at file: URL) throws -> [ServerJobRecord] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        return try JSONDecoder().decode([ServerJobRecord].self, from: Data(contentsOf: file))
    }
    func load() throws -> [ServerJobRecord] { try Self.records(at: file) }
    func orderedRecords() throws -> [ServerJobRecord] {
        let entries = try load()
        guard Set(entries.map(\.id)).count == entries.count else { throw JournalError.conflict }
        return entries.sorted {
            $0.created == $1.created ? $0.id < $1.id : $0.created > $1.created
        }
    }
    func unresolvedRecords() throws -> [ServerJobRecord] { try orderedRecords().filter(\.unresolved) }
    /// Compare the durable row again after the asynchronous GET. A stale screen
    /// cannot replace a newer receipt or clear an unrelated unknown request.
    func reconcile(_ approved: ServerJobRecord, id: String, appID: String, profileID: String, state: String, now: Date = Date()) throws {
        guard approved.acceptsReceipt(id: id, appID: appID, profileID: profileID, status: state) else { throw JournalError.conflict }
        try replace(approved, state: state, receiptAt: now)
    }
    func abandon(_ approved: ServerJobRecord) throws {
        guard approved.unresolved else { throw JournalError.conflict }
        try replace(approved, state: "user_abandoned_unknown", receiptAt: nil)
    }
    private func replace(_ approved: ServerJobRecord, state: String, receiptAt: Date?) throws {
        var entries = try load()
        let matches = entries.indices.filter { entries[$0].id == approved.id }
        guard matches.count == 1, let i = matches.first, entries[i] == approved else { throw JournalError.conflict }
        if entries[i].state == state, entries[i].lastReceiptAt != nil, receiptAt != nil { return }
        entries[i].state = state
        entries[i].lastReceiptAt = receiptAt
        try save(entries)
    }
    private func save(_ records: [ServerJobRecord]) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(records).write(to: file, options: .atomic)
    }
    func begin(appID: String, profileID: String, now: Date = Date()) throws -> ServerJobRecord {
        var entries = try load()
        guard !entries.contains(where: { $0.appID == appID && $0.state == "submission_unknown" }) else { throw JournalError.unresolved }
        guard entries.count < 5000 else { throw JournalError.full }
        let entry = ServerJobRecord(id: UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased(), appID: appID, profileID: profileID, created: now, state: "submission_unknown")
        entries.append(entry); try save(entries); return entry
    }
    func update(id: String, state: String, profileID: String? = nil) throws {
        var entries = try load()
        let matches = entries.indices.filter { entries[$0].id == id }
        guard matches.count == 1, let i = matches.first else { throw matches.isEmpty ? JournalError.missing : JournalError.conflict }
        guard entries[i].acceptsReceipt(id: id, appID: entries[i].appID, profileID: profileID ?? entries[i].profileID, status: state) else { throw JournalError.conflict }
        entries[i].state = state
        entries[i].lastReceiptAt = Date()
        try save(entries)
    }
    enum JournalError: LocalizedError {
        case unresolved, full, missing, conflict
        var errorDescription: String? {
            switch self {
            case .unresolved: return "存在未确认的提交，请先查询原任务，避免重复签名。"
            case .full: return "任务记录已满。"
            case .missing: return "本地任务记录不存在。"
            case .conflict: return "任务记录或服务器回执已变化，请重新读取；未修改原记录。"
            }
        }
    }
}

/// Batch selection is a read-only projection of exact journal rows. Never
/// infer missing IDs, silently shorten a selection, or change its order.
enum ServerJobBatchReview {
    static let limit = 50
    static func selected(_ records: [ServerJobRecord], ids: Set<String>) -> [ServerJobRecord]? {
        guard !ids.isEmpty, ids.count <= limit,
              Set(records.map(\.id)).count == records.count else { return nil }
        let rows = records.filter { ids.contains($0.id) }
        return rows.count == ids.count ? rows : nil
    }
    static func adding(_ visible: [ServerJobRecord], to ids: Set<String>) -> Set<String> {
        var result = ids
        for row in visible where result.count < limit { result.insert(row.id) }
        return result
    }
}

/// A due date is a review plan, not authorization to run an unattended job.
struct ServerRenewalPlan: Codable, Equatable {
    let appID: String
    let due: Date
    static func make(appID: String, due: Date, now: Date = Date()) throws -> ServerRenewalPlan {
        guard due > now, due.timeIntervalSince(now) <= 366 * 86400 else { throw PlanError.invalidDue }
        return .init(appID: appID, due: due)
    }
    func isDue(now: Date = Date()) -> Bool { due <= now }
    enum PlanError: LocalizedError {
        case invalidDue
        var errorDescription: String? { "续签检查时间须在未来一年内。" }
    }
}
extension ServerJobJournal {
    private var renewalFile: URL { file.deletingPathExtension().appendingPathExtension("renewals.json") }
    private func renewals() throws -> [String: ServerRenewalPlan] {
        guard FileManager.default.fileExists(atPath: renewalFile.path) else { return [:] }
        return try JSONDecoder().decode([String: ServerRenewalPlan].self, from: Data(contentsOf: renewalFile))
    }
    func renewal(appID: String) throws -> ServerRenewalPlan? { try renewals()[appID] }
    func setRenewal(appID: String, plan: ServerRenewalPlan?) throws {
        var entries = try renewals()
        entries[appID] = plan
        try FileManager.default.createDirectory(at: renewalFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(entries).write(to: renewalFile, options: .atomic)
    }
}
