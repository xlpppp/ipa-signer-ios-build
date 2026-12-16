import Foundation

/// Durable metadata only. No certificate, profile bytes, password or session.
/// A started row is never automatically retried, even without an output receipt.
struct LocalBatchSigningJournal: Codable, Equatable, Identifiable, Sendable {
    enum State: String, Codable, Sendable { case queued, started, review, recorded, pendingPublication }
    struct Row: Codable, Equatable, Identifiable, Sendable {
        let id: UUID
        let name: String
        let digest: String
        let components: [String]
        var state: State = .queued
        var updated: Date
        var outputName: String { id.uuidString + ".experimental.ipa" }
        func matches(_ record: LocalSignRecord) -> Bool {
            record.id == id && record.outputName == outputName && record.sourceName == name &&
            record.sourceSHA256 == digest && record.bundleIDs == components && ManualPublicationStore.valid(record)
        }
        func evidence(history: [LocalSignRecord], pending: [LocalSignRecord]) -> State {
            let receipts = history.filter { $0.id == id }, checkpoints = pending.filter { $0.id == id }
            guard receipts.count <= 1, checkpoints.count <= 1,
                  receipts.allSatisfy(matches), checkpoints.allSatisfy(matches),
                  receipts.isEmpty || checkpoints.isEmpty || receipts == checkpoints else { return .review }
            if state == .queued { return receipts.isEmpty && checkpoints.isEmpty ? .queued : .review }
            if !checkpoints.isEmpty { return .pendingPublication }
            if !receipts.isEmpty { return .recorded }
            return .review
        }
    }
    let id: UUID
    let created: Date
    let groupID: String
    let profileDigests: [String]
    var rows: [Row]
    var queued: [Row] { rows.filter { $0.state == .queued } }
    enum RecoveryDisposition: Equatable, Sendable {
        case awaitingReview, missingSource, changedConfiguration, notQueued, unknown
    }
    /// Names are only discovery keys, never proof of file identity or authorization.
    func recoveryDisposition(row: Row, states: [UUID: State], available: Set<String>, configurationMatches: Bool) -> RecoveryDisposition {
        guard valid, rows.contains(row), let state = states[row.id] else { return .unknown }
        guard row.state == .queued, state == .queued else { return .notQueued }
        guard configurationMatches else { return .changedConfiguration }
        guard available.contains(row.name) else { return .missingSource }
        return .awaitingReview
    }
    /// Missing inputs or contradictory receipts block only the affected rows.
    /// The caller must still re-read the journal and revalidate each digest.
    func recoverableRows(states: [UUID: State], available: Set<String>) -> [Row] {
        queued.filter { states[$0.id] == .queued && available.contains($0.name) }
    }
    /// A recovery selection may be narrowed by the user, never expanded beyond
    /// the currently available, unstarted rows of the same durable batch.
    func permitsRecoverySelection(_ names: Set<String>, states: [UUID: State], available: Set<String>) -> Bool {
        !names.isEmpty && names.isSubset(of: Set(recoverableRows(states: states, available: available).map(\.name)))
    }
    /// Preserve the original durable order when re-approving a subset. A name
    /// is only a selection key; digest and components must match separately.
    func orderedRecoveryNames(_ names: Set<String>, states: [UUID: State], available: Set<String>) -> [String]? {
        guard valid, permitsRecoverySelection(names, states: states, available: available) else { return nil }
        return recoverableRows(states: states, available: available).filter { names.contains($0.name) }.map(\.name)
    }
    /// Individual version selection requires the same exact published receipt as a batch.
    func installCandidate(row: Row, history: [LocalSignRecord], pending: [LocalSignRecord], available: Set<String>) -> LocalSignRecord? {
        guard rows.contains(row), row.evidence(history: history, pending: pending) == .recorded,
              available.contains(row.outputName), history.filter({ $0.outputName == row.outputName }).count == 1 else { return nil }
        return history.first(where: row.matches)
    }
    /// Multiple versions of the same main component require individual choice.
    func installCandidates(history: [LocalSignRecord], pending: [LocalSignRecord], available: Set<String>) -> [String: String] {
        let candidates = rows.compactMap { installCandidate(row: $0, history: history, pending: pending, available: available) }
        let counts = Dictionary(grouping: candidates, by: { $0.bundleIDs.first ?? "" })
        return Dictionary(uniqueKeysWithValues: candidates.compactMap { r -> (String, String)? in
            guard counts[r.bundleIDs.first ?? ""]?.count == 1, let digest = r.outputSHA256 else { return nil }
            return (r.outputName, digest)
        })
    }
    /// UI summary shares the same receipt classification as restore and installation.
    static func workbenchCounts(_ batches: [Self], history: [LocalSignRecord], pending: [LocalSignRecord]) throws -> (queued: Int, review: Int) {
        let rows = batches.flatMap { $0.rows }
        guard Set(rows.map(\.id)).count == rows.count else { throw Store.Failure.invalid }
        var queued = 0, review = 0
        for row in rows {
            switch row.evidence(history: history, pending: pending) {
            case .queued: queued += 1
            case .started, .review: review += 1
            case .recorded, .pendingPublication: break
            }
        }
        return (queued, review)
    }
    /// Workbench entries use durable receipt evidence and distinguish missing inputs
    /// from queued rows. Opening an entry never starts signing.
    struct WorkbenchRow: Identifiable, Equatable, Sendable {
        enum Category: String, CaseIterable, Sendable { case ready, missing, review }
        let batchID: UUID
        let row: Row
        let category: Category
        var id: UUID { row.id }
    }
    static func workbenchRows(_ batches: [Self], history: [LocalSignRecord], pending: [LocalSignRecord], available: Set<String>) throws -> [WorkbenchRow] {
        let rows = batches.flatMap { $0.rows }
        guard Set(rows.map(\.id)).count == rows.count else { throw Store.Failure.invalid }
        return batches.flatMap { batch in
            batch.rows.compactMap { row -> WorkbenchRow? in
                let category: WorkbenchRow.Category
                switch row.evidence(history: history, pending: pending) {
                case .queued: category = available.contains(row.name) ? .ready : .missing
                case .started, .review: category = .review
                case .recorded, .pendingPublication: return nil
                }
                return .init(batchID: batch.id, row: row, category: category)
            }
        }.sorted {
            if $0.row.updated != $1.row.updated { return $0.row.updated > $1.row.updated }
            return $0.id.uuidString < $1.id.uuidString
        }
    }
    /// A historical workbench link may only resolve its exact durable batch and row.
    static func focusedRow(batchID: UUID, rowID: UUID, in batches: [Self]) -> Row? {
        let matching = batches.filter { $0.id == batchID }
        guard matching.count == 1, batches.flatMap(\.rows).filter({ $0.id == rowID }).count == 1 else { return nil }
        return matching[0].rows.first { $0.id == rowID }
    }
    struct ReceiptOrigin: Equatable, Sendable {
        let batchID: UUID
        let record: LocalSignRecord
    }
    /// Build once per journal read. Duplicate row identities are retained as
    /// ambiguous, never resolved by batch order or timestamps.
    struct ReceiptOriginIndex {
        private struct Entry { let batchID: UUID; let row: Row }
        private let entries: [UUID: [Entry]]
        init?(_ batches: [LocalBatchSigningJournal]) {
            guard Set(batches.map(\.id)).count == batches.count, batches.allSatisfy(\.valid) else { return nil }
            entries = Dictionary(grouping: batches.flatMap { batch in
                batch.rows.map { Entry(batchID: batch.id, row: $0) }
            }, by: { $0.row.id })
        }
        func origin(_ record: LocalSignRecord) -> ReceiptOrigin? {
            guard let matches = entries[record.id], matches.count == 1, let entry = matches.first,
                  entry.row.state != .queued, entry.row.matches(record) else { return nil }
            return .init(batchID: entry.batchID, record: record)
        }
    }
    static func receiptOrigin(_ record: LocalSignRecord, in batches: [Self]) -> ReceiptOrigin? {
        ReceiptOriginIndex(batches)?.origin(record)
    }
    private static func hash(_ s: String) -> Bool { s.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil }
    var valid: Bool {
        !groupID.isEmpty && groupID.utf8.count <= 256 && !profileDigests.isEmpty && profileDigests.count <= 32 &&
        profileDigests.allSatisfy(Self.hash) && (1...LocalBatchSigningPolicy.maximumFiles).contains(rows.count) &&
        Set(rows.map(\.id)).count == rows.count && Set(rows.map(\.name)).count == rows.count && rows.allSatisfy {
            !$0.name.isEmpty && $0.name.utf8.count <= 255 && !$0.name.contains("/") && !$0.name.contains("\\") &&
            $0.name != "." && $0.name != ".." && $0.name.lowercased().hasSuffix(".ipa") && Self.hash($0.digest) &&
            LocalProfileReusePolicy.permits(requested: $0.components, saved: $0.components, exactOnly: true)
        }
    }
    mutating func transition(_ rowID: UUID, to next: State, now: Date = Date()) throws {
        guard let i = rows.firstIndex(where: { $0.id == rowID }) else { throw Store.Failure.invalid }
        let old = rows[i].state
        guard (old == .queued && next == .started) || (old == .started && [.recorded, .review, .pendingPublication].contains(next)) else { throw Store.Failure.invalid }
        rows[i].state = next; rows[i].updated = now
    }
    struct Store {
        let directory: URL
        enum Failure: Error { case invalid, conflict }
        private func path(_ id: UUID) -> URL { directory.appendingPathComponent(id.uuidString + ".json") }
        private func regular(_ url: URL) throws -> Bool {
            let v = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            return v.isRegularFile == true && v.isSymbolicLink == false && (v.fileSize ?? Int.max) <= 256 * 1024
        }
        private func verifyDirectory() throws {
            let v = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard v.isDirectory == true, v.isSymbolicLink == false else { throw Failure.invalid }
        }
        func load(_ id: UUID) throws -> LocalBatchSigningJournal {
            try verifyDirectory()
            let url = path(id)
            guard try regular(url) else { throw Failure.invalid }
            let j = try JSONDecoder().decode(LocalBatchSigningJournal.self, from: Data(contentsOf: url))
            guard j.id == id, j.valid else { throw Failure.invalid }
            return j
        }
        func all() throws -> [LocalBatchSigningJournal] {
            guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
            try verifyDirectory()
            return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]).filter { $0.pathExtension == "json" }.map {
                guard let id = UUID(uuidString: $0.deletingPathExtension().lastPathComponent), $0 == path(id) else { throw Failure.invalid }
                return try load(id)
            }.sorted { $0.created > $1.created }
        }
        func create(_ j: LocalBatchSigningJournal) throws {
            guard j.valid, j.rows.allSatisfy({ $0.state == .queued }) else { throw Failure.invalid }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try verifyDirectory()
            let temp = directory.appendingPathComponent(".new-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: temp) }
            try write(j, to: temp)
            try FileManager.default.moveItem(at: temp, to: path(j.id))
        }
        /// Main-actor callers serialize changes; stale snapshots are refused.
        func advance(_ prior: LocalBatchSigningJournal, row: UUID, to state: State) throws -> LocalBatchSigningJournal {
            guard try load(prior.id) == prior else { throw Failure.conflict }
            var next = prior; try next.transition(row, to: state)
            try write(next, to: path(next.id)); return next
        }
        private func write(_ j: LocalBatchSigningJournal, to url: URL) throws {
            let bytes = try JSONEncoder().encode(j)
            #if os(iOS)
            try bytes.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            #else
            try bytes.write(to: url, options: .atomic)
            #endif
        }
    }
}
