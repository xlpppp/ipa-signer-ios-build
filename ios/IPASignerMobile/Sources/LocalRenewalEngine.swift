import Foundation

/// No password, session, private key, or device pairing material is stored here.
/// Identity, app and source are pinned for every refresh. Only a verified
/// installation receipt may advance the installed expiry, not a signing result.
struct LocalRenewalPlan: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    let accountAlias: String
    var sourceName: String
    var sourceSHA256: String
    let bundleIDs: [String]
    var automatic: Bool
    var leadHours: Int
    var installedExpiry: Date?
    var installedTeam: String?
    var retryAfter: Date?
    var pendingOperation: UUID?
    var attempts: [LocalRenewalAttempt]
    var personal: LocalPersonalRenewalBinding? = nil
    var remindersEnabled: Bool? = nil
    var confirmedInstalledAt: Date? = nil
    var sourceRevisions: [LocalRenewalSourceRevision]? = nil
    // An explicit adoption can resolve a later stop without rewriting its history.
    var resolvedSourceUpdateID: UUID? = nil

    var requiresSourceUpdate: Bool {
        guard let stop = attempts.last, stop.state == .sourceUpdateRequired else { return false }
        return stop.id != resolvedSourceUpdateID
    }

    static func make(accountAlias: String, sourceName: String, sourceSHA256: String,
                     bundleIDs: [String], automatic: Bool = false, leadHours: Int = 48) throws -> Self {
        let alias = accountAlias.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !alias.isEmpty, alias.count <= 80, !alias.contains("@"),
              !sourceName.hasPrefix("."), !sourceName.contains("/"), !sourceName.contains("\\"),
              sourceName.lowercased().hasSuffix(".ipa"), !sourceName.isEmpty,
              sourceSHA256.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil,
              !bundleIDs.isEmpty, bundleIDs.count <= 32, Set(bundleIDs).count == bundleIDs.count,
              bundleIDs.allSatisfy({ $0.range(of: "^[A-Za-z0-9_-]+(?:\\.[A-Za-z0-9_-]+)+$", options: .regularExpression) != nil }),
              (24...72).contains(leadHours) else { throw LocalRenewalError.invalidPlan }
        return .init(id: UUID(), accountAlias: alias, sourceName: sourceName, sourceSHA256: sourceSHA256,
                     bundleIDs: bundleIDs, automatic: automatic, leadHours: leadHours, installedExpiry: nil,
                     installedTeam: nil, retryAfter: nil, pendingOperation: nil, attempts: [])
    }

    /// Initial installation is bound to the explicitly selected signing record.
    /// No alternative grant or automatic provisioning is permitted before the
    /// first observed installation. Older bindings may have no saved digest.
    var requiresInitialArtifact: Bool { installedExpiry == nil }
    /// Explicit recovery may only replace an uninstalled, non-pending binding.
    /// It never changes the automatic policy, source identity or prior attempts.
    var canRebindInitialArtifact: Bool {
        requiresInitialArtifact && personal != nil && confirmedInstalledAt == nil && pendingOperation == nil &&
        !attempts.contains(where: { $0.state == .installed }) && !requiresSourceUpdate
    }

    func acceptsArtifact(id: UUID, digest: String?) -> Bool {
        guard let binding = personal, let digest,
              digest.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil else { return false }
        guard !requiresInitialArtifact || id == binding.initialArtifactID else { return false }
        return id != binding.initialArtifactID || (binding.initialArtifactSHA256.map { $0 == digest } ?? true)
    }

    func due(at now: Date) -> Bool {
        guard automatic, pendingOperation == nil, !requiresManualReview, let installedExpiry,
              retryAfter.map({ $0 <= now }) ?? true else { return false }
        return installedExpiry.addingTimeInterval(-Double(leadHours) * 3600) <= now
    }
    private var requiresManualReview: Bool {
        requiresSourceUpdate || attempts.last?.state == .needsReview ||
        attempts.contains { $0.state == .pending }
    }
    func requiresAttention(at now: Date) -> Bool {
        if personal == nil || pendingOperation != nil || retryAfter == .distantFuture || requiresManualReview { return true }
        guard let expiry = installedExpiry else { return true }
        return expiry.addingTimeInterval(-Double(leadHours) * 3600) <= now
    }
    /// Read-only target for a pending operation. Do not infer an attempt from
    /// the latest row or a matching name. Conflicting journals remain visible
    /// through the plan, but cannot provide an exact operation link.
    func pendingAttemptID(in plans: [Self]) -> UUID? {
        guard let operation = pendingOperation,
              Set(plans.map(\.id)).count == plans.count,
              plans.filter({ $0.id == id }) == [self],
              plans.filter({ $0.pendingOperation == operation }).count == 1,
              attempts.last?.id == operation, attempts.last?.state == .pending || attempts.last?.state == .needsReview,
              attempts.filter({ $0.id == operation }).count == 1,
              plans.flatMap(\.attempts).filter({ $0.id == operation }).count == 1 else { return nil }
        return operation
    }
    /// Workbench projection only: never schedules or executes a renewal.
    /// A duplicate plan ID cannot be used for precise navigation.
    static func attentionPlans(_ plans: [Self], at now: Date) -> [Self]? {
        guard Set(plans.map(\.id)).count == plans.count else { return nil }
        func rank(_ plan: Self) -> Int {
            if plan.pendingOperation != nil { return 0 }
            if plan.requiresSourceUpdate { return 1 }
            if plan.retryAfter == .distantFuture { return 2 }
            if plan.personal == nil || plan.installedExpiry == nil { return 3 }
            return 4
        }
        return plans.filter { $0.requiresAttention(at: now) }.sorted { a, b in
            if rank(a) != rank(b) { return rank(a) < rank(b) }
            if a.installedExpiry != b.installedExpiry { return (a.installedExpiry ?? .distantFuture) < (b.installedExpiry ?? .distantFuture) }
            return a.id.uuidString < b.id.uuidString
        }
    }
    var nextDue: Date? {
        guard automatic, pendingOperation == nil, !requiresManualReview, retryAfter != .distantFuture, let installedExpiry else { return nil }
        return max(installedExpiry.addingTimeInterval(-Double(leadHours) * 3600), retryAfter ?? .distantPast)
    }
}

/// Display-only snapshot of approved identity. No credentials, profile bytes,
/// authorization, or install commands are copied into the batch history.
struct LocalRenewalBatchIdentity: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    let sourceName: String
    let sourceSHA256: String
    let accountAlias: String
    let bundleIDs: [String]
    let teamID: String?
    let deviceID: String?
    init(_ plan: LocalRenewalPlan) {
        id = plan.id; sourceName = plan.sourceName; sourceSHA256 = plan.sourceSHA256
        accountAlias = plan.accountAlias; bundleIDs = plan.bundleIDs
        teamID = plan.personal?.teamID; deviceID = plan.personal?.deviceID
    }
}

struct LocalRenewalBatchSnapshot: Codable, Identifiable, Equatable {
    let id: UUID
    let startedAt: Date
    var finishedAt: Date?
    let approved: [LocalRenewalBatchIdentity]
    var results: [UUID: String]
    // Optional for V1860 history. Never infer missing operation IDs from
    // later attempts or the current pending operation.
    var operationIDs: [UUID: UUID]? = nil
    private static let knownResults: Set<String> = ["已确认安装", "待核对", "账户待核对", "暂缓，原期限保留", "需要重新登录", "安装已变化，需采用新回执", "已停止，未开始", "计划已移除", "计划已变化，请重新选择", "未绑定"]
    var valid: Bool {
        let ids = Set(approved.map(\.id))
        let operations = operationIDs ?? [:]
        return !ids.isEmpty && ids.count == approved.count && Set(results.keys).isSubset(of: ids) &&
            Set(operations.keys).isSubset(of: ids) && Set(operations.values).count == operations.count &&
            operations.keys.allSatisfy { !["账户待核对", "已停止，未开始", "计划已移除", "计划已变化，请重新选择", "未绑定"].contains(results[$0] ?? "") } &&
            results.values.allSatisfy { Self.knownResults.contains($0) }
    }
}

/// A deliberately narrow export: no plan identity, path, digest, account,
/// device, team, application identifier, operation ID or raw response leaves
/// this projection. Ordinals are local to this report, not reusable IDs.
extension LocalRenewalBatchSnapshot {
    func redactedReport() throws -> String {
        guard valid else { throw LocalRenewalError.invalidPlan }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let rows = LocalRenewalBatchRow.rows(identities: approved, results: results,
            activeID: nil, running: false, operationIDs: operationIDs ?? [:])
        var lines = ["续期批次脱敏报告 / v1", "开始（UTC）：" + formatter.string(from: startedAt),
            "结束（UTC）：" + (finishedAt.map { formatter.string(from: $0) } ?? "未记录"),
            "批准项目：\(rows.count)", "历史结果，仅供核对，不代表当前设备状态或授权。"]
        for category in LocalRenewalBatchRow.Category.allCases where category != .all {
            lines.append(category.title + "：\(rows.filter { $0.category == category }.count)")
        }
        lines.append("")
        for (index, row) in rows.enumerated() {
            // Use the fixed category label, not arbitrary strings from storage.
            lines.append("项目 \(index + 1) | \(row.category.title) | 原操作记录：" + (row.operationID == nil ? "无" : "有"))
        }
        lines.append("未取得结果不代表未提交；本报告不能用于重放操作。")
        return lines.joined(separator: "\n")
    }
}

/// Separate, protected, atomic history. A process interruption leaves an open
/// snapshot; its absent outcomes must never be interpreted as safe retries.
struct LocalRenewalBatchStore {
    let file: URL
    func load() throws -> [LocalRenewalBatchSnapshot] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        let rows = try JSONDecoder().decode([LocalRenewalBatchSnapshot].self, from: Data(contentsOf: file))
        guard Set(rows.map(\.id)).count == rows.count, rows.allSatisfy(\.valid) else { throw LocalRenewalError.invalidPlan }
        return rows.sorted { $0.startedAt == $1.startedAt ? $0.id.uuidString < $1.id.uuidString : $0.startedAt > $1.startedAt }
    }
    func record(_ snapshot: LocalRenewalBatchSnapshot) throws -> [LocalRenewalBatchSnapshot] {
        guard snapshot.valid else { throw LocalRenewalError.invalidPlan }
        var rows = try load()
        if let i = rows.firstIndex(where: { $0.id == snapshot.id }) {
            let old = rows[i]
            guard old == snapshot || (old.startedAt == snapshot.startedAt && old.approved == snapshot.approved && old.finishedAt == nil &&
                old.results.allSatisfy { snapshot.results[$0.key] == $0.value } &&
                (old.operationIDs ?? [:]).allSatisfy { snapshot.operationIDs?[$0.key] == $0.value } &&
                (snapshot.operationIDs ?? [:]).keys.allSatisfy { old.results[$0] == nil || old.operationIDs?[$0] != nil }) else { throw LocalRenewalError.invalidPlan }
            rows[i] = snapshot
        } else { rows.append(snapshot) }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        #if os(iOS)
        try JSONEncoder().encode(rows).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try JSONEncoder().encode(rows).write(to: file, options: .atomic)
        #endif
        return rows.sorted { $0.startedAt == $1.startedAt ? $0.id.uuidString < $1.id.uuidString : $0.startedAt > $1.startedAt }
    }
}

/// Read-only projection of a single explicitly approved batch. Keep the
/// approved names even if the plan is later changed, filtered or removed.
/// A missing outcome after interruption is unknown, not a safe retry signal.
struct LocalRenewalBatchRow: Identifiable, Equatable {
    enum Category: String, CaseIterable, Identifiable {
        case all, confirmed, review, deferred, authentication, sourceChanged, skipped, incomplete
        var id: String { rawValue }
        var title: String {
            switch self {
            case .all: return "全部结果"
            case .confirmed: return "确认安装"
            case .review: return "待核对"
            case .deferred: return "暂缓"
            case .authentication: return "需登录"
            case .sourceChanged: return "需更新源"
            case .skipped: return "未执行"
            case .incomplete: return "未取得结果"
            }
        }
    }
    let plan: LocalRenewalBatchIdentity
    let result: String?
    let operationID: UUID?
    let active: Bool
    let running: Bool
    var id: UUID { plan.id }
    var category: Category {
        switch result {
        case "已确认安装": return .confirmed
        case "待核对", "账户待核对": return .review
        case "暂缓，原期限保留": return .deferred
        case "需要重新登录": return .authentication
        case "安装已变化，需采用新回执": return .sourceChanged
        case "已停止，未开始", "计划已移除", "计划已变化，请重新选择", "未绑定": return .skipped
        default: return .incomplete
        }
    }
    var title: String {
        result ?? (active ? "正在处理" : running ? "等待处理" : "未取得结果，需查看计划")
    }
    static func rows(approved: [LocalRenewalPlan], results: [UUID:String], activeID: UUID?, running: Bool) -> [Self] {
        rows(identities: approved.map(LocalRenewalBatchIdentity.init), results: results, activeID: activeID, running: running)
    }
    static func rows(identities: [LocalRenewalBatchIdentity], results: [UUID:String], activeID: UUID?, running: Bool,
                     operationIDs: [UUID:UUID] = [:]) -> [Self] {
        var seen = Set<UUID>()
        return identities.filter { seen.insert($0.id).inserted }.map {
            .init(plan:$0,result:results[$0.id],operationID:operationIDs[$0.id],active:running && activeID == $0.id,running:running)
        }
    }
    /// Same durable plan, not a filename match. This is navigation only;
    /// current plan review still uses the current approval flow.
    func currentPlan(in plans: [LocalRenewalPlan]) -> LocalRenewalPlan? {
        let matches = plans.filter { $0.id == plan.id }
        guard matches.count == 1, let current = matches.first,
              current.accountAlias == plan.accountAlias, current.bundleIDs == plan.bundleIDs,
              current.personal?.teamID == plan.teamID,
              current.personal?.deviceID == plan.deviceID else { return nil }
        return current
    }
    /// A historical operation link must be the ID captured by this batch,
    /// with a unique retained attempt in the original plan across the journal.
    func recordedAttempt(in plans: [LocalRenewalPlan]) -> LocalRenewalAttempt? {
        guard let operationID, let current = currentPlan(in: plans),
              Set(plans.map(\.id)).count == plans.count,
              plans.flatMap(\.attempts).filter({ $0.id == operationID }).count == 1 else { return nil }
        guard let attempt = current.attempts.first(where: { $0.id == operationID }),
              attempt.source.map({ $0 == plan }) ?? true else { return nil }
        return attempt
    }
}

extension LocalRenewalPlan {
    func recognizesArtifact(_ id: UUID, for attempt: LocalRenewalAttempt) -> Bool {
        if let pin = attempt.installedArtifact {
            return pin.operationID == attempt.id && pin.artifactID == id
        }
        if personal?.initialArtifactID == id || (sourceRevisions ?? []).contains(where: { $0.binding.initialArtifactID == id }) {
            return true
        }
        if id == attempt.id { return true }
        // The provider can reuse an earlier pre-submit output. It cannot
        // borrow a later operation, a different source, or an unknown result.
        return attempts.prefix(while: { $0.id != attempt.id }).contains { old in
            old.id == id && old.state == .deferred && (old.source == nil || old.source == attempt.source)
        }
    }
    /// Link a device journal operation to exactly one retained renewal attempt.
    /// This is historical navigation, not evidence of a successful installation.
    static func installationPlan(operationID: UUID, device: String, team: String, bundleIDs: [String],
                                 personalRecordID: UUID?, plans: [Self]) -> Self? {
        guard let personalRecordID, Set(plans.map(\.id)).count == plans.count else { return nil }
        let matches = plans.flatMap { plan in plan.attempts.filter { $0.id == operationID }.map { _ in plan } }
        guard matches.count == 1, let plan = matches.first, let binding = plan.personal,
              binding.deviceID == device, binding.teamID == team, plan.bundleIDs == bundleIDs,
              let attempt = plan.attempts.first(where: { $0.id == operationID }),
              plans.allSatisfy({ $0.pendingOperation != operationID || $0.id == plan.id }) else { return nil }
        if let source = attempt.source {
            guard source.id == plan.id, source.accountAlias == plan.accountAlias,
                  source.deviceID == device, source.teamID == team, source.bundleIDs == bundleIDs else { return nil }
        }
        guard plan.recognizesArtifact(personalRecordID, for: attempt) else { return nil }
        return plan
    }
}

/// Prior source identity and last installed grant remain available after an
/// explicitly confirmed application update. Older JSON records decode unchanged.
struct LocalRenewalSourceRevision: Codable, Equatable, Sendable {
    let sourceName: String
    let sourceSHA256: String
    let binding: LocalPersonalRenewalBinding
    let installedExpiry: Date?
    let replacedAt: Date
}

struct LocalPersonalRenewalBinding: Codable, Equatable, Sendable {
    let teamID: String
    let deviceID: String
    let remap: Bool
    let initialArtifactID: UUID
    var initialArtifactSHA256: String? = nil
}

/// The installation being renewed and the new installation have independent
/// operation and publication IDs. Never fill missing legacy fields from "latest".
struct LocalRenewalInstallation: Codable, Equatable, Sendable {
    let operationID: UUID
    let artifactID: UUID
    let digest: String
    let installedAt: Date
    let expiry: Date
}

struct LocalRenewalAttempt: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    let startedAt: Date
    var finishedAt: Date?
    var state: State
    var source: LocalRenewalBatchIdentity? = nil
    var sourceInstallation: LocalRenewalInstallation? = nil
    var installedArtifact: LocalRenewalInstallation? = nil
    enum State: String, Codable, Sendable {
        case pending, installed, needsReview, deferred, authenticationRequired, sourceUpdateRequired
        var displayTitle: String {
            switch self {
            case .pending: return "处理中 / 待核对"
            case .installed: return "已确认安装"
            case .needsReview: return "结果待核对"
            case .deferred: return "暂缓，原有效期保留"
            case .authenticationRequired: return "需要重新登录"
            case .sourceUpdateRequired: return "需要采用新安装回执"
            }
        }
    }
}

/// Provider must return this only after the device reports the matching app
/// installed with the new profile set. Imported/decoded CMS is not such proof.
struct LocalInstalledReceipt: Equatable {
    let operationID: UUID
    let accountAlias: String
    let sourceSHA256: String
    let bundleIDs: [String]
    let teamID: String
    let installedAt: Date
    let earliestExpiry: Date
}

enum LocalRenewalOutcome {
    case installed(LocalInstalledReceipt)
    // Use only before any uncertain Apple write/installation side effect.
    case deferred
    case authenticationRequired
    case sourceUpdateRequired
    // Uncertain side effects must be reconciled by operation ID, never replayed.
    case needsReview
}

enum LocalRenewalError: LocalizedError {
    case invalidPlan, missingPlan, busy, providerUnavailable, uncertain, invalidReceipt, existingInstallation
    var errorDescription: String? {
        switch self {
        case .invalidPlan: return "续期计划无效或重复。"
        case .missingPlan: return "续期计划不存在。"
        case .busy: return "已有续期任务执行中。"
        case .providerUnavailable: return "Apple ID 授权与本机安装引擎尚未接通，未执行续期。"
        case .uncertain: return "上次续期结果未确认，需核对设备实际状态后继续。"
        case .invalidReceipt: return "续期回执与原应用、账户或授权期限不一致。"
        case .existingInstallation: return "已有安装记录或续期计划；请先仅安装，再在已安装应用中采用新回执，不覆盖旧计划。"
        }
    }
}

@MainActor protocol LocalRenewalProvider: AnyObject {
    /// Provider owns Apple authentication, exact component provisioning,
    /// signing, paired-device installation and final installed-state query.
    func refresh(plan: LocalRenewalPlan, operationID: UUID) async throws -> LocalRenewalOutcome
    func reconcile(plan: LocalRenewalPlan, operationID: UUID) async throws -> LocalRenewalOutcome
}

struct LocalRenewalStore {
    let file: URL
    func load() throws -> [LocalRenewalPlan] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        return try JSONDecoder().decode([LocalRenewalPlan].self, from: Data(contentsOf: file))
    }
    func save(_ plans: [LocalRenewalPlan]) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        #if os(iOS)
        try JSONEncoder().encode(plans).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try JSONEncoder().encode(plans).write(to: file, options: .atomic)
        #endif
    }
}

/// Serializes account/device writes while preserving every attempt across mode
/// changes, restarts and failed refreshes. No provider is installed by default.
@MainActor final class LocalRenewalEngine {
    let store: LocalRenewalStore
    private(set) var running = false
    typealias EvidenceReader = @MainActor (LocalRenewalPlan, UUID?) throws -> LocalRenewalInstallation?
    private let readInstallation: EvidenceReader?
    private let accountRevision: @MainActor () -> UUID?
    init(store: LocalRenewalStore) {
        self.store = store
        #if os(iOS)
        readInstallation = LocalReceiptProjection.readRenewalInstallation
        accountRevision = { SideSignAccountService.shared.accountRevision }
        #else
        readInstallation = nil
        accountRevision = { nil }
        #endif
    }
    #if !os(iOS)
    init(store: LocalRenewalStore, evidence: @escaping EvidenceReader, revision: @escaping @MainActor () -> UUID?) {
        self.store = store; readInstallation = evidence; accountRevision = revision
    }
    #endif

    /// Keep malformed history readable, but refuse to write through ambiguous
    /// keys, an orphaned start, or another plan claiming the pending operation.
    private func checkedPlans() throws -> [LocalRenewalPlan] {
        let plans = try store.load(), attempts = plans.flatMap(\.attempts)
        let accounts = Dictionary(grouping: plans, by: \.accountAlias)
        guard Set(plans.map(\.id)).count == plans.count, Set(attempts.map(\.id)).count == attempts.count,
              accounts.values.allSatisfy({ group in Set(group.compactMap { $0.bundleIDs.first }).count == group.count }),
              plans.allSatisfy({ plan in
                  !plan.attempts.contains(where: { $0.state == .pending && $0.id != plan.pendingOperation }) &&
                  (plan.pendingOperation == nil || plan.pendingAttemptID(in: plans) != nil)
              }) else { throw LocalRenewalError.uncertain }
        return plans
    }

    private func priorInstallation(_ plan: LocalRenewalPlan) throws -> LocalRenewalInstallation? {
        guard let readInstallation else { return nil }
        let previous = plan.attempts.last { $0.state == .installed }
        let observed = try readInstallation(plan, previous?.id)
        guard let previous else {
            guard plan.requiresInitialArtifact, plan.confirmedInstalledAt == nil, observed == nil else { throw LocalRenewalError.invalidReceipt }
            return nil
        }
        guard let observed, observed.operationID == previous.id, observed.expiry == plan.installedExpiry,
              plan.confirmedInstalledAt.map({ $0 == observed.installedAt }) ?? true,
              previous.installedArtifact.map({ $0 == observed }) ?? true,
              previous.source.map({ $0 == LocalRenewalBatchIdentity(plan) }) ?? true else { throw LocalRenewalError.invalidReceipt }
        return observed
    }

    func add(_ plan: LocalRenewalPlan) throws {
        guard !running else { throw LocalRenewalError.busy }
        var plans = try checkedPlans()
        guard !plans.contains(where: { $0.id == plan.id || ($0.accountAlias == plan.accountAlias && $0.bundleIDs.first == plan.bundleIDs.first) }) else { throw LocalRenewalError.invalidPlan }
        plans.append(plan); try store.save(plans)
    }
    /// Only an explicit user action binds a generated personal artifact to a
    /// renewal plan. Existing installed identity and history are never reset.
    func enroll(_ plan: LocalRenewalPlan) throws -> LocalRenewalPlan {
        guard !running, let binding = plan.personal else { throw LocalRenewalError.invalidPlan }
        var values = try checkedPlans()
        if let index = values.firstIndex(where: { $0.accountAlias == plan.accountAlias && $0.bundleIDs.first == plan.bundleIDs.first }) {
            var previous = values[index]
            guard previous.pendingOperation == nil, previous.bundleIDs == plan.bundleIDs,
                  previous.sourceSHA256 == plan.sourceSHA256, previous.sourceName == plan.sourceName,
                  previous.installedTeam.map({ $0 == binding.teamID }) ?? true else { throw LocalRenewalError.invalidPlan }
            if let old = previous.personal {
                guard old.teamID == binding.teamID, old.deviceID == binding.deviceID, old.remap == binding.remap else { throw LocalRenewalError.invalidPlan }
            }
            previous.personal = binding; previous.automatic = plan.automatic; previous.leadHours = plan.leadHours
            values[index] = previous; try store.save(values); return previous
        }
        guard !values.contains(where: { $0.id == plan.id }) else { throw LocalRenewalError.invalidPlan }
        values.append(plan); try store.save(values); return plan
    }
    /// The personal signing result action is an initial-install action, not
    /// an implicit change of a previously observed renewal plan.
    func enrollInitial(_ plan: LocalRenewalPlan) throws -> LocalRenewalPlan {
        guard !running, let binding = plan.personal, plan.requiresInitialArtifact,
              plan.acceptsArtifact(id: binding.initialArtifactID, digest: binding.initialArtifactSHA256) else { throw LocalRenewalError.invalidPlan }
        let matches = try store.load().filter { $0.accountAlias == plan.accountAlias && $0.bundleIDs.first == plan.bundleIDs.first }
        guard matches.count <= 1 else { throw LocalRenewalError.invalidPlan }
        if let existing = matches.first {
            guard existing.installedExpiry == nil, existing.confirmedInstalledAt == nil,
                  !existing.attempts.contains(where: { $0.state == .installed }),
                  !existing.requiresSourceUpdate else { throw LocalRenewalError.existingInstallation }
            guard existing.pendingOperation == nil else { throw LocalRenewalError.uncertain }
        }
        return try enroll(plan)
    }
    /// Save an explicitly selected replacement signed artifact without invoking
    /// any provider. The caller verifies the published file and personal record.
    func rebindInitial(_ expected: LocalRenewalPlan, artifactID: UUID, digest: String) throws -> LocalRenewalPlan {
        guard !running, expected.canRebindInitialArtifact, let old = expected.personal,
              digest.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil else { throw LocalRenewalError.invalidPlan }
        var values = try store.load()
        let matching = values.indices.filter { values[$0].id == expected.id ||
            (values[$0].accountAlias == expected.accountAlias && values[$0].bundleIDs.first == expected.bundleIDs.first) }
        guard matching.count == 1, let index = matching.first, values[index] == expected else { throw LocalRenewalError.invalidPlan }
        var updated = expected
        updated.personal = .init(teamID: old.teamID, deviceID: old.deviceID, remap: old.remap,
                                 initialArtifactID: artifactID, initialArtifactSHA256: digest)
        values[index] = updated; try store.save(values); return updated
    }
    /// Adopt a durable, device-observed installation, without another Apple
    /// request or installation. The caller must bind this receipt to the
    /// current paired-device catalog and the original personal signing record.
    /// Changing the source is explicit, and only within the same identity.
    func enrollObserved(_ plan: LocalRenewalPlan, receipt: LocalInstalledReceipt,
                        allowSourceUpdate: Bool = false, preserveExistingPolicy: Bool = false, now: Date = Date()) throws -> LocalRenewalPlan {
        guard !running, let binding = plan.personal, receipt.accountAlias == plan.accountAlias,
              receipt.sourceSHA256 == plan.sourceSHA256, receipt.bundleIDs == plan.bundleIDs,
              receipt.teamID == binding.teamID, receipt.installedAt <= now,
              receipt.earliestExpiry > now, receipt.earliestExpiry > receipt.installedAt,
              receipt.earliestExpiry.timeIntervalSince(receipt.installedAt) <= 8*86400 else { throw LocalRenewalError.invalidReceipt }
        var values = try checkedPlans()
        // A receipt can belong to exactly one plan, even after an explicit update.
        let evidence = try readInstallation?(plan, receipt.operationID)
        if readInstallation != nil {
            guard let evidence, evidence.operationID == receipt.operationID, evidence.artifactID == binding.initialArtifactID,
                  evidence.digest == binding.initialArtifactSHA256, evidence.installedAt == receipt.installedAt,
                  evidence.expiry == receipt.earliestExpiry else { throw LocalRenewalError.invalidReceipt }
        }
        let matching = values.firstIndex { $0.accountAlias == plan.accountAlias && $0.bundleIDs.first == plan.bundleIDs.first }
        guard !values.enumerated().contains(where: { $0.offset != matching &&
            ($0.element.id == plan.id || $0.element.attempts.contains { $0.id == receipt.operationID })
        }) else { throw LocalRenewalError.invalidReceipt }
        var current = plan
        if let i = matching {
            let previous = values[i]
            guard previous.pendingOperation == nil, previous.bundleIDs == plan.bundleIDs,
                  previous.installedTeam.map({$0 == binding.teamID}) ?? true else { throw LocalRenewalError.invalidPlan }
            if let old = previous.personal {
                guard old.teamID == binding.teamID, old.deviceID == binding.deviceID, old.remap == binding.remap else { throw LocalRenewalError.invalidPlan }
            } else {
                // Older unbound plans can be bound, but not switched to a new source.
                guard previous.sourceSHA256 == plan.sourceSHA256, previous.sourceName == plan.sourceName else { throw LocalRenewalError.invalidPlan }
            }
            let lastInstalled = previous.confirmedInstalledAt ?? previous.attempts.filter{$0.state == .installed}.compactMap(\.finishedAt).max()
            let sameOperation = previous.attempts.contains{$0.id == receipt.operationID && $0.state == .installed}
            current = previous
            if sameOperation {
                // An older receipt must not replace the current source/expiry.
                guard current.sourceSHA256 == plan.sourceSHA256, current.sourceName == plan.sourceName,
                      let original = current.attempts.last(where: { $0.state == .installed }),
                      original.id == receipt.operationID,
                      original.installedArtifact.map({ $0 == evidence }) ?? true,
                      current.installedExpiry == receipt.earliestExpiry,
                      current.confirmedInstalledAt.map({ receipt.installedAt == $0 }) ?? true else { throw LocalRenewalError.invalidReceipt }
                if !preserveExistingPolicy { current.automatic = plan.automatic; current.leadHours = plan.leadHours }
                values[i] = current; try store.save(values); return current
            }
            guard lastInstalled.map({ receipt.installedAt > $0 }) ?? (previous.installedExpiry == nil) else { throw LocalRenewalError.invalidReceipt }
            if let j = previous.attempts.firstIndex(where: { $0.id == receipt.operationID }) {
                // Manual pause cleared pendingOperation. Re-read both sides of
                // the original attempt; a freshly constructed plan alone is not evidence.
                let attempt = previous.attempts[j]
                guard attempt.state == .needsReview, attempt.finishedAt != nil, attempt.installedArtifact == nil,
                      attempt.source == LocalRenewalBatchIdentity(previous),
                      previous.sourceName == plan.sourceName, previous.sourceSHA256 == plan.sourceSHA256,
                      receipt.installedAt >= attempt.startedAt.addingTimeInterval(-60),
                      receipt.earliestExpiry > (previous.installedExpiry ?? .distantPast),
                      previous.attempts.dropFirst(j + 1).allSatisfy({
                          ($0.state == .sourceUpdateRequired || $0.state == .deferred) &&
                          $0.source == attempt.source && $0.sourceInstallation == attempt.sourceInstallation
                      }),
                      let readInstallation, let evidence,
                      try priorInstallation(previous) == attempt.sourceInstallation,
                      try readInstallation(previous, receipt.operationID) == evidence
                else { throw LocalRenewalError.invalidReceipt }
                current.attempts[j].state = .installed
                current.attempts[j].finishedAt = now
                current.attempts[j].installedArtifact = evidence
                current.installedTeam = binding.teamID
                current.installedExpiry = evidence.expiry
                current.confirmedInstalledAt = evidence.installedAt
                current.retryAfter = nil
                current.resolvedSourceUpdateID = previous.requiresSourceUpdate ? previous.attempts.last?.id : nil
                values[i] = current
                try store.save(values)
                return current
            }
            if previous.sourceName != plan.sourceName || previous.sourceSHA256 != plan.sourceSHA256 {
                guard allowSourceUpdate, let old = previous.personal else { throw LocalRenewalError.invalidPlan }
                var revisions = previous.sourceRevisions ?? []
                revisions.append(.init(sourceName:previous.sourceName,sourceSHA256:previous.sourceSHA256,binding:old,installedExpiry:previous.installedExpiry,replacedAt:now))
                current.sourceRevisions = revisions
                current.sourceName = plan.sourceName; current.sourceSHA256 = plan.sourceSHA256
            }
        }
        current.personal = binding
        if matching == nil || !preserveExistingPolicy { current.automatic = plan.automatic; current.leadHours = plan.leadHours }
        current.installedTeam = binding.teamID; current.installedExpiry = receipt.earliestExpiry
        current.confirmedInstalledAt = receipt.installedAt; current.retryAfter = nil
        let source = LocalRenewalBatchIdentity(current)
        current.attempts.append(.init(id:receipt.operationID,startedAt:receipt.installedAt,finishedAt:now,state:.installed,
                                      source: source, installedArtifact: evidence))
        if let i = matching { values[i] = current } else { values.append(current) }
        try store.save(values); return current
    }
    func acknowledgeUncertain(_ id: UUID) throws {
        guard !running else { throw LocalRenewalError.busy }
        var values = try checkedPlans()
        guard let i = values.firstIndex(where: { $0.id == id }), let op = values[i].pendingOperation,
              let j = values[i].attempts.firstIndex(where: { $0.id == op }) else { throw LocalRenewalError.missingPlan }
        values[i].attempts[j].state = .needsReview
        values[i].attempts[j].finishedAt = Date()
        values[i].pendingOperation = nil; values[i].automatic = false; values[i].retryAfter = nil
        try store.save(values)
    }
    func configure(_ id: UUID, automatic: Bool, leadHours: Int) throws {
        guard !running else { throw LocalRenewalError.busy }
        guard (24...72).contains(leadHours) else { throw LocalRenewalError.invalidPlan }
        var plans = try store.load()
        guard let index = plans.firstIndex(where: { $0.id == id }) else { throw LocalRenewalError.missingPlan }
        plans[index].automatic = automatic; plans[index].leadHours = leadHours
        try store.save(plans)
    }
    /// Explicitly resume authentication-paused plans after the user has
    /// successfully restored the exact saved account and free Team(s).
    /// This does not invoke Apple, replay unknown writes, enable automatic
    /// renewal on manual plans, or change any installed expiry/receipt.
    func resumeAuthentication(accountAlias: String, verifiedTeams: Set<String>, expectedPlan: LocalRenewalPlan? = nil) throws -> Int {
        guard !running else { throw LocalRenewalError.busy }
        guard !verifiedTeams.isEmpty else { throw LocalRenewalError.invalidPlan }
        var plans = try store.load()
        // An unresolved write on this account remains an account-wide stop.
        guard !plans.contains(where: { $0.accountAlias == accountAlias && $0.pendingOperation != nil }) else {
            throw LocalRenewalError.uncertain
        }
        if let expectedPlan {
            guard plans.contains(expectedPlan), expectedPlan.accountAlias == accountAlias,
                  let binding = expectedPlan.personal, verifiedTeams.contains(binding.teamID),
                  expectedPlan.pendingOperation == nil, expectedPlan.retryAfter == .distantFuture,
                  expectedPlan.attempts.last?.state == .authenticationRequired else { throw LocalRenewalError.invalidPlan }
        }
        var changed = 0
        for i in plans.indices {
            guard expectedPlan == nil || plans[i].id == expectedPlan?.id,
                  plans[i].accountAlias == accountAlias, let binding = plans[i].personal,
                  verifiedTeams.contains(binding.teamID), plans[i].pendingOperation == nil,
                  plans[i].retryAfter == .distantFuture,
                  plans[i].attempts.last?.state == .authenticationRequired else { continue }
            plans[i].retryAfter = nil; changed += 1
        }
        if changed > 0 { try store.save(plans) }
        return changed
    }
    func configureReminder(_ id: UUID, enabled: Bool) throws {
        guard !running else { throw LocalRenewalError.busy }
        var values = try store.load()
        guard let index = values.firstIndex(where:{$0.id == id}) else { throw LocalRenewalError.missingPlan }
        values[index].remindersEnabled = enabled; try store.save(values)
    }
    func refresh(_ id: UUID, provider: LocalRenewalProvider?, now: Date = Date(),
                 onOperation: @MainActor (UUID) -> Void = { _ in }) async throws {
        guard !running else { throw LocalRenewalError.busy }
        guard let provider else { throw LocalRenewalError.providerUnavailable }
        try Task.checkCancellation()
        var plans = try checkedPlans()
        guard let i = plans.firstIndex(where: { $0.id == id }) else { throw LocalRenewalError.missingPlan }
        guard plans[i].pendingOperation == nil, !plans.contains(where:{$0.accountAlias == plans[i].accountAlias && $0.pendingOperation != nil}) else { throw LocalRenewalError.uncertain }
        guard !plans[i].requiresSourceUpdate,
              !plans.contains(where: { $0.accountAlias == plans[i].accountAlias && $0.retryAfter == .distantFuture }) else { throw LocalRenewalError.invalidPlan }
        let source = LocalRenewalBatchIdentity(plans[i])
        let original = try priorInstallation(plans[i])
        let operation = UUID(), revision = accountRevision()
        plans[i].pendingOperation = operation
        plans[i].attempts.append(.init(id: operation, startedAt: now, finishedAt: nil, state: .pending,
                                       source: source, sourceInstallation: original))
        try store.save(plans)
        running = true; defer { running = false }
        onOperation(operation)
        let outcome: LocalRenewalOutcome
        do {
            guard !Task.isCancelled, accountRevision() == revision, try checkedPlans().contains(plans[i]) else { throw LocalRenewalError.uncertain }
            outcome = try await provider.refresh(plan: plans[i], operationID: operation)
        }
        catch {
            try finish(expected: plans[i], operation: operation, outcome: .needsReview, at: Date())
            throw LocalRenewalError.uncertain
        }
        try finish(expected: plans[i], operation: operation,
                   outcome: Task.isCancelled || accountRevision() != revision ? .needsReview : outcome, at: Date())
    }
    func reconcile(_ id: UUID, provider: LocalRenewalProvider?,
                   onOperation: @MainActor (UUID) -> Void = { _ in }) async throws {
        guard !running else { throw LocalRenewalError.busy }
        guard let provider else { throw LocalRenewalError.providerUnavailable }
        let plans = try checkedPlans(), revision = accountRevision()
        guard let plan = plans.first(where: { $0.id == id }), let operation = plan.pendingAttemptID(in: plans) else { throw LocalRenewalError.missingPlan }
        running = true; defer { running = false }
        onOperation(operation)
        let outcome = try await provider.reconcile(plan: plan, operationID: operation)
        // A readback cannot prove that a prior command was never submitted.
        // Only an exact installation receipt may resolve this pending operation.
        if case .installed = outcome, !Task.isCancelled, accountRevision() == revision {
            try finish(expected: plan, operation: operation, outcome: outcome, at: Date())
        } else { try finish(expected: plan, operation: operation, outcome: .needsReview, at: Date()) }
    }
    /// Manual batch uses the same durable single-operation path. Reconcile
    /// pending work read-only; never start more writes on an unresolved account.
    /// Results distinguish successful receipts from deferred and skipped work.
    func refreshSelected(_ ids: [UUID], provider: LocalRenewalProvider?, now: Date = Date(),
                         approved: [LocalRenewalPlan]? = nil, shouldStop: @MainActor () -> Bool = { false },
                         onOperation: @MainActor (UUID, UUID) -> Void = { _, _ in },
                         onProgress: @MainActor ([UUID: String], UUID?) -> Void = { _, _ in }) async throws -> [UUID: String] {
        guard !running else { throw LocalRenewalError.busy }
        guard let provider else { throw LocalRenewalError.providerUnavailable }
        let current = try checkedPlans(), revision = accountRevision()
        let requested = Set(ids)
        guard !requested.isEmpty, requested.isSubset(of:Set(current.map(\.id))) else { throw LocalRenewalError.invalidPlan }
        if let approved {
            guard approved.count == requested.count, Set(approved.map(\.id)) == requested,
                  approved.allSatisfy({ $0.personal != nil && current.contains($0) }) else { throw LocalRenewalError.invalidPlan }
        }
        let selected = current.filter { requested.contains($0.id) && $0.personal != nil }
        var results = Dictionary(uniqueKeysWithValues: current.filter { requested.contains($0.id) && $0.personal == nil }.map { ($0.id,"未绑定") })
        onProgress(results, nil)
        // Publish the latest completed results even when a later store read fails.
        defer { onProgress(results, nil) }
        var blocked = Set<String>()
        // Pending operations first, so a confirmed readback can unblock the account.
        let ordered = selected.filter { $0.pendingOperation != nil } + selected.filter { $0.pendingOperation == nil }
        func markStopped() {
            for remaining in ordered where results[remaining.id] == nil {
                // Stopping a readback does not make its original write unstarted.
                results[remaining.id] = remaining.pendingOperation == nil ? "已停止，未开始" : "待核对"
            }
        }
        for item in ordered {
            if Task.isCancelled || shouldStop() || accountRevision() != revision {
                // Already completed operations retain their results; untouched
                // plans remain exactly as stored and are not replayed.
                markStopped()
                break
            }
            onProgress(results, item.id)
            defer { onProgress(results, nil) }
            guard !Task.isCancelled, !shouldStop(), accountRevision() == revision else {
                markStopped()
                break
            }
            let live = try checkedPlans()
            guard let plan = live.first(where:{$0.id == item.id}) else { results[item.id] = "计划已移除"; continue }
            if plan != item { results[plan.id] = "计划已变化，请重新选择"; continue }
            if plan.pendingOperation == nil && plan.requiresSourceUpdate {
                results[plan.id] = "安装已变化，需采用新回执"; continue
            }
            if plan.pendingOperation == nil && live.contains(where: { $0.accountAlias == plan.accountAlias && $0.retryAfter == .distantFuture }) {
                results[plan.id] = "需要重新登录"; blocked.insert(plan.accountAlias); continue
            }
            if plan.pendingOperation == nil && (blocked.contains(plan.accountAlias) || live.contains(where:{$0.accountAlias == plan.accountAlias && $0.pendingOperation != nil})) {
                results[plan.id] = "账户待核对"; continue
            }
            do {
                var operationID: UUID?
                let capture: @MainActor (UUID) -> Void = { operation in
                    operationID = operation
                    onOperation(plan.id, operation)
                }
                if plan.pendingOperation != nil { try await reconcile(plan.id,provider:provider,onOperation:capture) }
                else { try await refresh(plan.id,provider:provider,now:now,onOperation:capture) }
                let saved = try store.load()
                let row = LocalRenewalBatchRow(plan: .init(plan), result: nil, operationID: operationID, active: false, running: false)
                switch row.recordedAttempt(in: saved)?.state {
                case .installed: results[plan.id] = "已确认安装"
                case .deferred: results[plan.id] = "暂缓，原期限保留"
                case .authenticationRequired: results[plan.id] = "需要重新登录"; blocked.insert(plan.accountAlias)
                case .sourceUpdateRequired: results[plan.id] = "安装已变化，需采用新回执"
                default: results[plan.id] = "待核对"; blocked.insert(plan.accountAlias)
                }
            } catch {
                results[plan.id] = "待核对"; blocked.insert(plan.accountAlias)
            }
        }
        return results
    }
    func refreshDue(provider: LocalRenewalProvider?, now: Date = Date()) async throws {
        guard let provider else { throw LocalRenewalError.providerUnavailable }
        let current = try checkedPlans(), revision = accountRevision()
        // An account with an unresolved side effect must be reconciled before
        // more Apple writes on that account. Other accounts may still renew.
        var blocked = Set(current.filter { $0.pendingOperation != nil || $0.retryAfter == .distantFuture }.map(\.accountAlias))
        var firstError: Error?
        for plan in current.filter({ $0.due(at: now) }).sorted(by: { ($0.nextDue ?? .distantFuture) < ($1.nextDue ?? .distantFuture) }) {
            try Task.checkCancellation()
            guard accountRevision() == revision else { throw LocalRenewalError.uncertain }
            guard !blocked.contains(plan.accountAlias) else { continue }
            let live = try store.load()
            guard let latest = live.first(where: { $0.id == plan.id }), latest == plan, latest.due(at: now),
                  !live.contains(where: { $0.accountAlias == latest.accountAlias && ($0.pendingOperation != nil || $0.retryAfter == .distantFuture) }) else { continue }
            do {
                try await refresh(plan.id, provider: provider, now: now)
            } catch {
                blocked.insert(plan.accountAlias)
                if firstError == nil { firstError = error }
            }
            if let saved = try store.load().first(where: { $0.id == plan.id }),
               saved.pendingOperation != nil || saved.retryAfter == .distantFuture {
                blocked.insert(plan.accountAlias)
            }
        }
        if let firstError { throw firstError }
    }
    private func finish(expected: LocalRenewalPlan, operation: UUID, outcome: LocalRenewalOutcome, at now: Date) throws {
        var plans = try checkedPlans()
        guard let i = plans.firstIndex(of: expected), plans[i].pendingOperation == operation,
              let j = plans[i].attempts.firstIndex(where: { $0.id == operation }) else { throw LocalRenewalError.uncertain }
        var plan = plans[i]
        var state: LocalRenewalAttempt.State = .needsReview
        var invalid = false
        switch outcome {
        case .installed(let receipt):
            if let original = plan.attempts[j].sourceInstallation {
                guard try priorInstallation(plan) == original else { throw LocalRenewalError.invalidReceipt }
            }
            let evidence = try readInstallation?(plan, operation)
            if readInstallation == nil || (evidence?.operationID == operation && evidence?.installedAt == receipt.installedAt && evidence?.expiry == receipt.earliestExpiry),
               plan.attempts[j].source.map({ $0 == LocalRenewalBatchIdentity(plan) }) ?? true,
               receipt.operationID == operation, receipt.accountAlias == plan.accountAlias,
               receipt.sourceSHA256 == plan.sourceSHA256, receipt.bundleIDs == plan.bundleIDs,
               receipt.teamID.range(of: "^[A-Z0-9]{10}$", options: .regularExpression) != nil,
               plan.installedTeam.map({ $0 == receipt.teamID }) ?? true,
               plan.personal.map({ $0.teamID == receipt.teamID }) ?? true,
               receipt.installedAt >= plan.attempts[j].startedAt.addingTimeInterval(-60),
               receipt.installedAt <= now.addingTimeInterval(60),
               receipt.earliestExpiry > now, receipt.earliestExpiry > (plan.installedExpiry ?? .distantPast),
               receipt.earliestExpiry.timeIntervalSince(receipt.installedAt) <= 8 * 86400 {
                plan.attempts[j].installedArtifact = evidence
                plan.installedTeam = receipt.teamID; plan.installedExpiry = receipt.earliestExpiry; plan.confirmedInstalledAt = receipt.installedAt
                plan.retryAfter = nil; plan.pendingOperation = nil; state = .installed
            } else { invalid = true }
        case .deferred:
            plan.retryAfter = now.addingTimeInterval(4 * 3600); plan.pendingOperation = nil; state = .deferred
        case .authenticationRequired:
            plan.retryAfter = .distantFuture; plan.pendingOperation = nil; state = .authenticationRequired
        case .sourceUpdateRequired:
            plan.automatic = false; plan.retryAfter = nil; plan.pendingOperation = nil; state = .sourceUpdateRequired
        case .needsReview: break
        }
        plan.attempts[j].state = state; plan.attempts[j].finishedAt = now
        plans[i] = plan; try store.save(plans)
        if invalid { throw LocalRenewalError.invalidReceipt }
        if state == .needsReview { throw LocalRenewalError.uncertain }
    }
}

struct AnisetteEndpoint: Codable, Equatable, Identifiable {
    let name: String; let url: URL
    var id: String { url.absoluteString }
    static let presets: [Self] = [
        .init(name: "SideStore", url: URL(string: "https://ani.sidestore.io")!),
        .init(name: "SideStore (.app)", url: URL(string: "https://ani.sidestore.app")!),
        .init(name: "SideStore (.zip)", url: URL(string: "https://ani.sidestore.zip")!),
        .init(name: "SideStore (New)", url: URL(string: "https://new.ani.sidestore.io")!)
    ]
    static func custom(name: String, address: String) throws -> Self {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 60,
              var parts = URLComponents(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
              parts.scheme?.lowercased() == "https", let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.path == "" || parts.path == "/" else { throw LocalRenewalError.invalidPlan }
        parts.scheme = "https"; parts.host = host.lowercased(); parts.path = ""
        guard let url = parts.url else { throw LocalRenewalError.invalidPlan }
        return .init(name: name, url: url)
    }
}
