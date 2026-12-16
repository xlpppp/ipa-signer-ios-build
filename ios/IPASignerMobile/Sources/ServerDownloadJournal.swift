import Foundation

/// Local-only, versioned download evidence. A started attempt after process
/// death is unknown, not a queued download. No URL, cookies or credentials.
struct ServerDownloadRecord: Codable, Identifiable, Equatable {
    enum State: String, Codable, CaseIterable { case started, saved, failed }
    struct FileEvidence: Codable, Equatable {
        let name: String
        let size: UInt64
        let inode: UInt64
        let volume: UInt64
        let modified: Date
        let created: Date
        let sha256: String
        init(snapshot: LocalFileDeletionApproval, sha256: String) {
            name = snapshot.url.lastPathComponent; size = snapshot.size
            inode = snapshot.inode; volume = snapshot.volume
            modified = snapshot.modified; created = snapshot.created; self.sha256 = sha256
        }
        func approval(directory: URL) -> LocalFileDeletionApproval? {
            guard name.range(of: "^[a-z0-9-]+\\.ipa$", options: .regularExpression) != nil,
                  sha256.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil else { return nil }
            let url = directory.appendingPathComponent(name)
            let expected = LocalFileDeletionApproval(url: url, size: size, inode: inode, volume: volume, modified: modified, created: created)
            return expected.unchanged ? expected : nil
        }
    }
    /// Explicit selection identity, never inferred from timestamps or file names.
    struct BatchContext: Codable, Equatable {
        let id: UUID
        let position: Int
        let selectedCount: Int
        var valid: Bool { (1...10).contains(selectedCount) && (1...selectedCount).contains(position) }
    }
    let id: UUID
    let kind: String
    let recordID: String
    let startedAt: Date
    var state: State
    var finishedAt: Date?
    var file: FileEvidence?
    var batch: BatchContext? = nil
    var artifactKey: String { kind + ":" + recordID }
    /// A slot is the immutable original selection context, not a retry ID.
    /// Its absence means an unrestricted slot filter; a malformed or different
    /// slot cannot be substituted by a matching filename or timestamp.
    func matchesHistorySlot(_ context: BatchContext?) -> Bool {
        guard let context else { return true }
        return context.valid && batch == context
    }
    var valid: Bool {
        guard ["original", "signed", "external"].contains(kind),
              recordID.range(of: "^[0-9a-f]{32}$", options: .regularExpression) != nil,
              batch?.valid ?? true else { return false }
        switch state {
        case .started: return file == nil && finishedAt == nil
        case .failed: return file == nil && finishedAt != nil
        case .saved:
            guard let file, finishedAt != nil, file.size > 0, file.size <= 4 * 1024 * 1024 * 1024,
                  file.sha256.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil,
                  file.name.range(of: "^" + kind + "-" + recordID + "(-[0-9a-f]{16}(-[0-9a-f]{64})?)?\\.ipa$", options: .regularExpression) != nil else { return false }
            return true
        }
    }
}

/// Latest attempt per explicit selection slot, not an execution queue.
/// Timestamp ties are ambiguous: UUID order is never used to infer causality.
struct ServerDownloadBatchSummary: Identifiable, Equatable {
    let id: UUID
    let kind: String
    let selectedCount: Int
    let startedCount: Int
    let attemptCount: Int
    let latestAt: Date
    let latestSavedCount: Int
    let latestFailedCount: Int
    let latestUnknownCount: Int
    let latestAttemptIDs: Set<UUID>
    let ambiguousAttemptIDs: Set<UUID>
    /// Latest failed/unknown receipts, including every ambiguous candidate.
    /// Unrecorded positions have no receipt and are represented only as a count.
    let reviewAttemptIDs: Set<UUID>
    var unrecordedCount: Int { selectedCount - startedCount }
    var needsReview: Bool { latestFailedCount > 0 || latestUnknownCount > 0 || unrecordedCount > 0 }
    static func summaries(_ rows: [ServerDownloadRecord]) -> [Self] {
        Dictionary(grouping: rows.filter { $0.batch != nil }, by: { $0.batch!.id }).compactMap { id, attempts in
            guard let first = attempts.first, let batch = first.batch, let latest = attempts.map(\.startedAt).max(),
                  ServerDownloadJournal.validRecords(attempts) else { return nil }
            let slots = Dictionary(grouping: attempts, by: { $0.batch!.position })
            var saved = 0, failed = 0, unknown = 0
            var newest = Set<UUID>(), ambiguous = Set<UUID>(), review = Set<UUID>()
            for slot in slots.values {
                guard let date = slot.map(\.startedAt).max() else { continue }
                let candidates = slot.filter { $0.startedAt == date }
                newest.formUnion(candidates.map(\.id))
                guard candidates.count == 1, let row = candidates.first else {
                    unknown += 1; ambiguous.formUnion(candidates.map(\.id)); review.formUnion(candidates.map(\.id)); continue
                }
                switch row.state {
                case .saved: saved += 1
                case .failed: failed += 1; review.insert(row.id)
                case .started: unknown += 1; review.insert(row.id)
                }
            }
            return Self(id: id, kind: first.kind, selectedCount: batch.selectedCount,
                        startedCount: slots.count, attemptCount: attempts.count, latestAt: latest,
                        latestSavedCount: saved, latestFailedCount: failed, latestUnknownCount: unknown,
                        latestAttemptIDs: newest, ambiguousAttemptIDs: ambiguous, reviewAttemptIDs: review)
        }.sorted { $0.latestAt == $1.latestAt ? $0.id.uuidString < $1.id.uuidString : $0.latestAt > $1.latestAt }
    }
}

struct ServerDownloadJournal {
    let file: URL
    let scope: String
    private struct Envelope: Codable {
        let schema: Int
        let scope: String
        let records: [ServerDownloadRecord]
    }
    enum Failure: LocalizedError {
        case invalid, full, changed
        var errorDescription: String? {
            switch self {
            case .invalid: return "下载历史不可读取或版本不兼容；原文件已保留。"
            case .full: return "下载历史已达到记录上限；本次不会覆盖旧历史。"
            case .changed: return "原下载回执已变化，未使用其他记录。"
            }
        }
    }
    func load() throws -> [ServerDownloadRecord] {
        let data: Data
        do { data = try Data(contentsOf: file) }
        catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError { return [] }
        let envelope = try JSONDecoder().decode(Envelope.self, from: data)
        guard [1, 2].contains(envelope.schema), envelope.scope == scope,
              envelope.schema != 1 || envelope.records.allSatisfy({ $0.batch == nil }),
              Self.validRecords(envelope.records) else { throw Failure.invalid }
        return envelope.records.sorted { $0.startedAt == $1.startedAt ? $0.id.uuidString < $1.id.uuidString : $0.startedAt > $1.startedAt }
    }
    fileprivate static func validRecords(_ records: [ServerDownloadRecord]) -> Bool {
        guard records.count <= 5000, Set(records.map(\.id)).count == records.count,
              records.allSatisfy(\.valid) else { return false }
        // Every retry must retain the same kind, selection size, artifact and slot.
        for attempts in Dictionary(grouping: records.filter { $0.batch != nil }, by: { $0.batch!.id }).values {
            guard let first = attempts.first, let context = first.batch else { return false }
            var slots: [Int: String] = [:], artifacts: [String: Int] = [:]
            for row in attempts {
                guard let b = row.batch, row.kind == first.kind, b.selectedCount == context.selectedCount,
                      slots[b.position].map({ $0 == row.artifactKey }) ?? true,
                      artifacts[row.artifactKey].map({ $0 == b.position }) ?? true else { return false }
                slots[b.position] = row.artifactKey; artifacts[row.artifactKey] = b.position
            }
        }
        return true
    }
    private func save(_ records: [ServerDownloadRecord]) throws {
        guard Self.validRecords(records) else { throw Failure.invalid }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(Envelope(schema: 2, scope: scope, records: records))
        #if os(iOS)
        try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: file, options: .atomic)
        #endif
    }
    func begin(kind: String, recordID: String, now: Date = Date(), batch: ServerDownloadRecord.BatchContext? = nil) throws -> ServerDownloadRecord {
        var rows = try load()
        guard rows.count < 5000 else { throw Failure.full }
        let row = ServerDownloadRecord(id: UUID(), kind: kind, recordID: recordID, startedAt: now, state: .started, batch: batch)
        guard row.valid else { throw Failure.invalid }
        rows.append(row); try save(rows); return row
    }
    func finish(_ approved: ServerDownloadRecord, state: ServerDownloadRecord.State, evidence: ServerDownloadRecord.FileEvidence? = nil, now: Date = Date()) throws {
        var rows = try load()
        guard approved.state == .started, state != .started,
              let i = rows.firstIndex(where: { $0.id == approved.id }), rows[i] == approved else { throw Failure.changed }
        rows[i].state = state; rows[i].finishedAt = now; rows[i].file = evidence
        guard rows[i].valid else { throw Failure.invalid }
        try save(rows)
    }
    func exact(_ record: ServerDownloadRecord) throws -> ServerDownloadRecord {
        guard let current = try load().first(where: { $0.id == record.id }), current == record else { throw Failure.changed }
        return current
    }
}

/// Aggregate only the loaded, identity-scoped attempts. Unrecorded slots
/// are a separate coverage indicator, never synthetic failed receipts.
struct ServerDownloadReviewSummary: Equatable {
    let reviewAttemptIDs: Set<UUID>
    let batchesWithReceipts: Int
    let batchesWithUnrecorded: Int
    static func make(_ rows: [ServerDownloadRecord], batches: [ServerDownloadBatchSummary]) -> Self {
        let ids = Set(rows.map(\.id))
        let inScope = Set(rows.compactMap { $0.batch?.id })
        let batchRows = batches.filter { inScope.contains($0.id) }
        let independent = rows.filter { $0.batch == nil && $0.state != .saved }.map(\.id)
        let reviewIDs = Set(batchRows.flatMap(\.reviewAttemptIDs)).intersection(ids).union(independent)
        return Self(reviewAttemptIDs: reviewIDs,
                    batchesWithReceipts: batchRows.filter { !$0.reviewAttemptIDs.intersection(ids).isEmpty }.count,
                    batchesWithUnrecorded: batchRows.filter { $0.unrecordedCount > 0 }.count)
    }
}

/// Coverage is computed from identity-scoped history before display filters.
/// A filtered-out record is not a missing selection or a failed task.
struct ServerDownloadCoverage: Equatable {
    let loadedAttempts: Int
    let visibleAttempts: Int
    let recordedSlots: Int
    let selectedSlots: Int
    let unrecordedSlots: Int
    let ambiguousCandidates: Int
    let independentAttempts: Int
    var hiddenAttempts: Int { loadedAttempts - visibleAttempts }
    static func make(scoped: [ServerDownloadRecord], visible: [ServerDownloadRecord], batches: [ServerDownloadBatchSummary]) -> Self {
        let scopedIDs = Set(scoped.map(\.id))
        let batchIDs = Set(scoped.compactMap { $0.batch?.id })
        let summaries = batches.filter { batchIDs.contains($0.id) }
        return Self(loadedAttempts: scopedIDs.count,
                    visibleAttempts: Set(visible.map(\.id)).intersection(scopedIDs).count,
                    recordedSlots: summaries.reduce(0) { $0 + $1.startedCount },
                    selectedSlots: summaries.reduce(0) { $0 + $1.selectedCount },
                    unrecordedSlots: summaries.reduce(0) { $0 + $1.unrecordedCount },
                    ambiguousCandidates: Set(summaries.flatMap(\.ambiguousAttemptIDs)).intersection(scopedIDs).count,
                    independentAttempts: scoped.filter { $0.batch == nil }.count)
    }
}

/// Immutable per-read history index. Scope is applied before creating the
/// batch summaries, and selected-batch lookup never scans unrelated attempts.
struct ServerDownloadHistorySnapshot {
    let rows: [ServerDownloadRecord]
    let batches: [ServerDownloadBatchSummary]
    let batchByID: [UUID: ServerDownloadBatchSummary]
    private let rowsByBatch: [UUID: [ServerDownloadRecord]]
    private let rowsByID: [UUID: ServerDownloadRecord]
    enum Disposition: String, CaseIterable, Identifiable {
        case latestRecorded, latestReview, earlier, independentRecorded, independentReview
        var id: String { rawValue }
        var label: String {
            switch self {
            case .latestRecorded: return "批次最新 · 已入库回执"
            case .latestReview: return "批次最新 · 待核对"
            case .earlier: return "较早批次尝试"
            case .independentRecorded: return "独立尝试 · 已记录"
            case .independentReview: return "独立尝试 · 待核对"
            }
        }
    }
    struct Overview: Equatable {
        let latestRecorded: Int
        let latestReview: Int
        let earlier: Int
        let independentRecorded: Int
        let independentReview: Int
        var total: Int { latestRecorded + latestReview + earlier + independentRecorded + independentReview }
    }
    init?(records: [ServerDownloadRecord], artifactKeys: Set<String>?, batchSlot: ServerDownloadRecord.BatchContext?) {
        guard ServerDownloadJournal.validRecords(records), batchSlot?.valid ?? true,
              artifactKeys?.allSatisfy({ $0.range(of: "^(original|signed|external):[0-9a-f]{32}$", options: .regularExpression) != nil }) ?? true else { return nil }
        rows = records.filter { (artifactKeys?.contains($0.artifactKey) ?? true) && $0.matchesHistorySlot(batchSlot) }
        batches = ServerDownloadBatchSummary.summaries(rows)
        batchByID = Dictionary(uniqueKeysWithValues: batches.map { ($0.id, $0) })
        rowsByBatch = Dictionary(grouping: rows.filter { $0.batch != nil }, by: { $0.batch!.id })
        rowsByID = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
    }
    /// Only the exact immutable row in the entry scope may be classified.
    func disposition(_ row: ServerDownloadRecord, batchID: UUID?) -> Disposition? {
        guard rowsByID[row.id] == row, batchID == nil || row.batch?.id == batchID else { return nil }
        guard let context = row.batch else { return row.state == .saved ? .independentRecorded : .independentReview }
        guard let summary = batchByID[context.id] else { return nil }
        if summary.reviewAttemptIDs.contains(row.id) { return .latestReview }
        if summary.latestAttemptIDs.contains(row.id) { return .latestRecorded }
        return .earlier
    }
    func reviewRows(batchID: UUID?, batchOnly: Bool) -> [ServerDownloadRecord] {
        scoped(batchID: batchID).filter { !batchOnly || $0.batch != nil }
    }
    func overview(batchID: UUID?, batchOnly: Bool) -> Overview {
        let selected = reviewRows(batchID: batchID, batchOnly: batchOnly)
        var counts: [Disposition: Int] = [:]
        for row in selected {
            if let value = disposition(row, batchID: batchID) { counts[value, default: 0] += 1 }
        }
        return .init(latestRecorded: counts[.latestRecorded, default: 0], latestReview: counts[.latestReview, default: 0],
                     earlier: counts[.earlier, default: 0], independentRecorded: counts[.independentRecorded, default: 0],
                     independentReview: counts[.independentReview, default: 0])
    }
    func scoped(batchID: UUID?) -> [ServerDownloadRecord] {
        guard let batchID else { return rows }
        return rowsByBatch[batchID] ?? []
    }
    func summaries(batchID: UUID?) -> [ServerDownloadBatchSummary] {
        guard let batchID else { return batches }
        return batchByID[batchID].map { [$0] } ?? []
    }
}

/// Counts exact currently loaded server record identities against the local
/// journal, independent of task status or the presentation filters.
struct ServerDownloadArtifactCoverage: Equatable {
    let loaded: Int
    let withReceipts: Int
    let reviewArtifacts: Int
    let attempts: Int
    var withoutReceipts: Int { loaded - withReceipts }
    static func keys(kind: String, ids: [String]) -> Set<String>? {
        guard ["original", "signed", "external"].contains(kind), Set(ids).count == ids.count,
              ids.allSatisfy({ $0.range(of: "^[0-9a-f]{32}$", options: .regularExpression) != nil }) else { return nil }
        return Set(ids.map { kind + ":" + $0 })
    }
    static func make(keys: Set<String>?, records: [ServerDownloadRecord]?) -> Self? {
        guard let keys, let records else { return nil }
        let scoped = records.filter { keys.contains($0.artifactKey) }
        let review = ServerDownloadReviewSummary.make(scoped, batches: ServerDownloadBatchSummary.summaries(scoped))
        return .init(loaded: keys.count, withReceipts: Set(scoped.map(\.artifactKey)).count,
                     reviewArtifacts: Set(scoped.filter { review.reviewAttemptIDs.contains($0.id) }.map(\.artifactKey)).count,
                     attempts: scoped.count)
    }
}

/// Per-record history index built once from the current authenticated journal.
/// Individual attempts remain independent; batch retries use latest slot evidence.
struct ServerDownloadTaskSummary: Equatable {
    let attempts: Int
    let savedAttempts: Int
    let reviewAttempts: Int
    let latestAt: Date?
    let batchReviewAttempts: Int
    let independentReviewAttempts: Int
    let earlierAttempts: Int
    static let empty = Self(attempts: 0, savedAttempts: 0, reviewAttempts: 0, latestAt: nil,
                            batchReviewAttempts: 0, independentReviewAttempts: 0, earlierAttempts: 0)
    var reviewDetail: String {
        "批次最新待核对 \(batchReviewAttempts) · 独立待核对 \(independentReviewAttempts) · 较早尝试 \(earlierAttempts)"
    }
    static func index(records: [ServerDownloadRecord]?) -> [String: Self]? {
        guard let records, let snapshot = ServerDownloadHistorySnapshot(records: records, artifactKeys: nil, batchSlot: nil) else { return nil }
        return Dictionary(grouping: records, by: \.artifactKey).mapValues { rows in
            let dispositions = rows.compactMap { snapshot.disposition($0, batchID: nil) }
            let batchReview = dispositions.filter { $0 == .latestReview }.count
            let independentReview = dispositions.filter { $0 == .independentReview }.count
            return Self(attempts: rows.count, savedAttempts: rows.filter { $0.state == .saved }.count,
                        reviewAttempts: batchReview + independentReview, latestAt: rows.map(\.startedAt).max(),
                        batchReviewAttempts: batchReview, independentReviewAttempts: independentReview,
                        earlierAttempts: dispositions.filter { $0 == .earlier }.count)
        }
    }
    static func artifact(kind: String, id: String, loadedKeys: Set<String>?, index: [String: Self]?) -> Self? {
        guard let loadedKeys, let index, let key = ServerDownloadArtifactCoverage.keys(kind: kind, ids: [id])?.first,
              loadedKeys.contains(key) else { return nil }
        return index[key] ?? .empty
    }
    enum Filter: String, CaseIterable, Identifiable {
        case all, review, recorded, missing, unknown
        var id: String { rawValue }
        var label: String {
            switch self {
            case .all: return "全部回执状态"
            case .review: return "有待核对回执"
            case .recorded: return "已记录 · 无待核对"
            case .missing: return "无已读回执"
            case .unknown: return "回执未知"
            }
        }
        static func state(_ summary: ServerDownloadTaskSummary?) -> Self {
            guard let summary else { return .unknown }
            if summary.reviewAttempts > 0 { return .review }
            return summary.attempts > 0 ? .recorded : .missing
        }
        func matches(_ summary: ServerDownloadTaskSummary?) -> Bool {
            self == .all || self == Self.state(summary)
        }
    }
    /// Count only validated, explicitly loaded identities. The caller may pass
    /// a smaller visible set, but must never treat an unknown scope as empty.
    static func coverage(keys: Set<String>?, loadedKeys: Set<String>?, index: [String: Self]?) -> ServerDownloadArtifactCoverage? {
        guard let keys, let loadedKeys, keys.isSubset(of: loadedKeys), let index else { return nil }
        let values = keys.map { index[$0] ?? .empty }
        return .init(loaded: keys.count, withReceipts: values.filter { $0.attempts > 0 }.count,
                     reviewArtifacts: values.filter { $0.reviewAttempts > 0 }.count,
                     attempts: values.reduce(0) { $0 + $1.attempts })
    }
    static func signed(id: String, loadedKeys: Set<String>?, index: [String: Self]?) -> Self? {
        artifact(kind: "signed", id: id, loadedKeys: loadedKeys, index: index)
    }
}


/// Separate local selection intent, never a download receipt or automatic queue.
/// A slot is marked before invoking a transfer, even if history cannot be written.
struct ServerDownloadPlan: Codable, Equatable, Identifiable {
    let id: UUID
    let kind: String
    let ids: [String]
    let created: Date
    var attempted: Set<String> = []
    var valid: Bool {
        ["original", "signed", "external"].contains(kind) && (1...10).contains(ids.count) &&
        Set(ids).count == ids.count && ids.allSatisfy { $0.range(of: "^[0-9a-f]{32}$", options: .regularExpression) != nil } && attempted.isSubset(of: Set(ids))
    }
    var unstarted: [String] { ids.filter { !attempted.contains($0) } }
    func context(_ id: String) -> ServerDownloadRecord.BatchContext? {
        guard valid, let position = ids.firstIndex(of: id) else { return nil }
        return .init(id: self.id, position: position + 1, selectedCount: ids.count)
    }
    /// An observed receipt always excludes a slot from recovery, even if the
    /// independent selection marker and receipt store disagree.
    func recoveryIDs(records: [ServerDownloadRecord]) throws -> [String] {
        guard valid, ServerDownloadJournal.validRecords(records) else { throw Store.Failure.invalid }
        let matching = records.filter { $0.batch?.id == id }
        guard matching.allSatisfy({ $0.kind == kind && context($0.recordID) == $0.batch }) else { throw Store.Failure.changed }
        let observed = Set(matching.map(\.recordID))
        return unstarted.filter { !observed.contains($0) }
    }
    /// A restored selection may shrink, never expand or reorder the original slots.
    func orderedRecoverySelection(_ selected: Set<String>, available: [String]) -> [String]? {
        guard valid, !selected.isEmpty, Set(available).count == available.count,
              Set(available).isSubset(of: Set(unstarted)), selected.isSubset(of: Set(available)) else { return nil }
        return ids.filter { selected.contains($0) }
    }
    /// Discard only untouched intent. The journal itself is never deleted.
    func mayDiscard(records: [ServerDownloadRecord]) throws -> Bool {
        let recoverable = try recoveryIDs(records: records)
        return attempted.isEmpty && recoverable == ids
    }
    struct Store {
        let file: URL
        let scope: String
        enum Failure: LocalizedError {
            case invalid, changed, full
            var errorDescription: String? { "下载选择计划不可读取、已变化或已满；保留原记录，不自动执行。" }
        }
        private struct Envelope: Codable { let schema: Int; let scope: String; let plans: [ServerDownloadPlan] }
        func load() throws -> [ServerDownloadPlan] {
            let bytes: Data
            do {
                let v = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
                guard v.isRegularFile == true, v.isSymbolicLink == false, (v.fileSize ?? Int.max) <= 1024 * 1024 else { throw Failure.invalid }
                bytes = try Data(contentsOf: file)
            } catch let e as NSError where e.domain == NSCocoaErrorDomain && e.code == NSFileReadNoSuchFileError { return [] }
            let e = try JSONDecoder().decode(Envelope.self, from: bytes)
            guard e.schema == 1, e.scope == scope, e.plans.count <= 200,
                  Set(e.plans.map(\.id)).count == e.plans.count, e.plans.allSatisfy(\.valid) else { throw Failure.invalid }
            return e.plans.sorted { $0.created > $1.created }
        }
        private func save(_ plans: [ServerDownloadPlan]) throws {
            let dir = file.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let v = try dir.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard v.isDirectory == true, v.isSymbolicLink == false else { throw Failure.invalid }
            let data = try JSONEncoder().encode(Envelope(schema: 1, scope: scope, plans: plans))
            #if os(iOS)
            try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            #else
            try data.write(to: file, options: .atomic)
            #endif
        }
        func exact(_ prior: ServerDownloadPlan) throws -> ServerDownloadPlan {
            guard let current = try load().first(where: { $0.id == prior.id }), current == prior else { throw Failure.changed }
            return current
        }
        func create(_ plan: ServerDownloadPlan) throws {
            var rows = try load()
            guard rows.count < 200 else { throw Failure.full }
            guard plan.valid, plan.attempted.isEmpty, !rows.contains(where: { $0.id == plan.id }) else { throw Failure.changed }
            rows.append(plan); try save(rows)
        }
        func discardUnused(_ prior: ServerDownloadPlan, records: [ServerDownloadRecord]) throws {
            var rows = try load()
            guard let i = rows.firstIndex(where: { $0.id == prior.id }), rows[i] == prior,
                  try prior.mayDiscard(records: records) else { throw Failure.changed }
            rows.remove(at: i); try save(rows)
        }
        func mark(_ prior: ServerDownloadPlan, id: String) throws -> ServerDownloadPlan {
            var rows = try load()
            guard let i = rows.firstIndex(where: { $0.id == prior.id }), rows[i] == prior,
                  prior.unstarted.contains(id) else { throw Failure.changed }
            rows[i].attempted.insert(id); try save(rows); return rows[i]
        }
    }
}
