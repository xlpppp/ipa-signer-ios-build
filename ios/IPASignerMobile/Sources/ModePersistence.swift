import Foundation

// Offline records contain display metadata only. They are never used for a
// mutation, installation, authentication, or authorization decision.
struct ServerCatalogSnapshot: Codable, Equatable {
    struct App: Codable, Identifiable, Equatable {
        let id: String; let title: String; let bundleID: String; let version: String
    }
    struct Profile: Codable, Identifiable, Equatable {
        let id: String; let name: String; let bundlePattern: String; let type: String
    }
    struct Job: Codable, Identifiable, Equatable {
        let id: String; let title: String; let bundleID: String; let status: String; let createdAt: String; let finishedAt: String?
    }
    let fetchedAt: Date
    let apps: [App]; let profiles: [Profile]; let jobs: [Job]
}

// Strictly separate each origin's last observed metadata from local IPA files.
struct ModeMetadataStore {
    let directory: URL
    func file(scope: String) throws -> URL {
        guard scope.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil else { throw Failure.scope }
        return directory.appendingPathComponent(scope + ".json")
    }
    func load(scope: String) throws -> ServerCatalogSnapshot? {
        let url = try file(scope: scope)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try JSONDecoder().decode(ServerCatalogSnapshot.self, from: Data(contentsOf: url))
    }
    func merged(_ snapshot: ServerCatalogSnapshot, scope: String) throws -> ServerCatalogSnapshot {
        // The server catalog is paged/limited. Retain previously observed job
        // summaries as history; the current app/profile list remains authoritative.
        let prior = try load(scope: scope)
        var history: [String: ServerCatalogSnapshot.Job] = [:]
        for job in prior?.jobs ?? [] { history[job.id] = job }
        for job in snapshot.jobs { history[job.id] = job }
        return .init(fetchedAt: snapshot.fetchedAt, apps: snapshot.apps, profiles: snapshot.profiles,
                     jobs: history.values.sorted { a,b in a.createdAt == b.createdAt ? a.id > b.id : a.createdAt > b.createdAt })
    }
    func save(_ snapshot: ServerCatalogSnapshot, scope: String) throws {
        let url = try file(scope: scope)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        #if os(iOS)
        try JSONEncoder().encode(snapshot).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try JSONEncoder().encode(snapshot).write(to: url, options: .atomic)
        #endif
    }
    enum Failure: Error { case scope }
}

struct LocalSignRecord: Codable, Identifiable, Equatable, Sendable {
    let id: UUID; let sourceName: String; let outputName: String; let bundleIDs: [String]; let created: Date; let profileExpiry: Date?
    // Artifact creation is not an installation receipt.
    let status: String
    // Optional for compatibility with pre-DEV02 historical records.
    var sourceSHA256: String? = nil
    var outputSHA256: String? = nil
    // New personal publications carry their durable identity; old records decode without it.
    var personalRecordID: UUID? = nil
    /// Present only explicitly recorded, unambiguous personal publications of
    /// the same original bytes and component set; legacy unmarked rows are not
    /// guessed from their filenames. The selected record is re-read on save.
    static func initialReplacementCandidates(sourceName: String, sourceDigest: String, bundleIDs: [String],
                                             history: [Self], pending: [Self], now: Date = Date()) -> [Self] {
        history.filter { item in
            item.personalRecordID == item.id && item.sourceName == sourceName && item.sourceSHA256 == sourceDigest &&
            item.bundleIDs == bundleIDs && (item.profileExpiry.map { $0 > now } ?? false) &&
            item.publishedInstallDigest(history: history, pending: pending) != nil
        }.sorted { $0.created == $1.created ? $0.id.uuidString < $1.id.uuidString : $0.created > $1.created }
    }
    /// Historical renewal navigation is based on the saved personal publication
    /// identity and original source, not on a current filename or install state.
    /// Expired or absent outputs can still have a valid historical record.
    static func renewalPublication(id: UUID, sourceName: String, sourceDigest: String,
                                   bundleIDs: [String], artifactDigest: String?, history: [Self]) -> Self? {
        let output = id.uuidString + ".experimental.ipa"
        let matches = history.filter { $0.id == id || $0.outputName == output }
        guard matches.count == 1, let item = matches.first, item.id == id, item.personalRecordID == id,
              ManualPublicationStore.valid(item), item.sourceName == sourceName, item.sourceSHA256 == sourceDigest,
              item.bundleIDs == bundleIDs, artifactDigest == nil || item.outputSHA256 == artifactDigest else { return nil }
        return item
    }
    static func publishedDigest(outputName: String, mainID: String?, history: [Self], pending: [Self]) -> String? {
        let matches = history.filter { $0.outputName == outputName }
        guard matches.count == 1, let record = matches.first,
              mainID == nil || record.bundleIDs.first == mainID else { return nil }
        return record.publishedInstallDigest(history: history, pending: pending)
    }
    func publishedInstallDigest(history: [LocalSignRecord], pending: [LocalSignRecord]) -> String? {
        guard ManualPublicationStore.valid(self), history.filter({ $0.id == id || $0.outputName == outputName }) == [self],
              !pending.contains(where: { $0.id == id || $0.outputName == outputName }) else { return nil }
        return outputSHA256
    }
}
/// Identity of a specific Personal Team signing output. A missing or damaged
/// personal record must not turn a known personal install into a manual install.
struct PersonalInstallReference: Equatable, Sendable {
    let id: UUID
    let digest: String
    var outputName: String { id.uuidString + ".experimental.ipa" }
    static func nameID(_ name: String) -> UUID? {
        let suffix = ".experimental.ipa"
        guard name.hasSuffix(suffix), let id = UUID(uuidString: String(name.dropLast(suffix.count))),
              name == id.uuidString + suffix else { return nil }
        return id
    }
    static func make(id: UUID, name: String?, digest: String?) -> Self? {
        guard let name, nameID(name) == id, let digest,
              digest.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil else { return nil }
        return .init(id: id, digest: digest)
    }
    static func requiredID(name: String, claims: [UUID?]) throws -> UUID? {
        let ids = Set(claims.compactMap { $0 })
        guard ids.count <= 1 else { throw ModeMetadataStore.Failure.scope }
        if let id = ids.first, nameID(name) != id { throw ModeMetadataStore.Failure.scope }
        return ids.first
    }
    static func matchesReceipt(publicationID: UUID?, receiptID: UUID?) -> Bool {
        publicationID == nil || publicationID == receiptID
    }
    static func validate(name: String, requiredID: UUID?, loaded: Self?, expected: Self?, historyDigest: String?, retryDigest: String?) throws {
        if requiredID != nil || expected != nil || loaded != nil {
            guard let loaded, Self.make(id: loaded.id, name: name, digest: loaded.digest) == loaded, requiredID == nil || requiredID == loaded.id,
                  expected == nil || expected == loaded, historyDigest == nil || historyDigest == loaded.digest,
                  retryDigest == nil || retryDigest == loaded.digest else { throw ModeMetadataStore.Failure.scope }
        }
    }
}
/// Navigation from the live file library to its manual publication record.
/// This is metadata linkage only; the installer and history export retain their
/// own content digest and authorization checks.
enum LocalArtifactPublication: Equatable {
    case untracked, conflict, pending(UUID), historical(UUID), published(UUID, String)
    static func classify(outputName: String, history: [LocalSignRecord], pending: [LocalSignRecord]) -> Self {
        let saved = history.filter { $0.outputName == outputName }
        let waiting = pending.filter { $0.outputName == outputName }
        guard saved.count <= 1, waiting.count <= 1 else { return .conflict }
        if let item = waiting.first {
            guard ManualPublicationStore.valid(item), pending.filter({ $0.id == item.id }) == [item],
                  history.filter({ $0.id == item.id }) == saved,
                  saved.isEmpty || saved == [item] else { return .conflict }
            return .pending(item.id)
        }
        guard let item = saved.first else { return .untracked }
        guard history.filter({ $0.id == item.id }) == [item], !pending.contains(where: { $0.id == item.id }) else { return .conflict }
        if let digest = item.publishedInstallDigest(history: history, pending: pending) { return .published(item.id, digest) }
        return .historical(item.id)
    }
}
struct LocalSignHistoryStore: Sendable {
    let file: URL
    func load() throws -> [LocalSignRecord] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        return try JSONDecoder().decode([LocalSignRecord].self, from: Data(contentsOf: file))
    }
    /// A known artifact must still match the bytes originally generated. Old
    /// records without a digest remain readable and are explicitly unbound.
    func expectedDigest(outputName: String) throws -> String? {
        let matches = try load().filter { $0.outputName == outputName }
        let hashes = Set(matches.compactMap(\.outputSHA256))
        guard hashes.count <= 1, hashes.allSatisfy({ $0.range(of: "^[a-f0-9]{64}$", options:.regularExpression) != nil }) else { throw ModeMetadataStore.Failure.scope }
        return hashes.first
    }
    /// All installation entry points reject unfinished manual publications.
    /// Untracked and legacy artifacts retain the existing explicit review path.
    func installationDigest(outputName: String, pending: [LocalSignRecord]) throws -> String? {
        let history = try load()
        let matches = history.filter { $0.outputName == outputName }
        guard !pending.contains(where: { candidate in candidate.outputName == outputName || matches.contains(where: { $0.id == candidate.id }) }) else {
            throw ModeMetadataStore.Failure.scope
        }
        guard matches.count <= 1 else { throw ModeMetadataStore.Failure.scope }
        guard let record = matches.first else { return nil }
        guard history.filter({ $0.id == record.id }).count == 1 else { throw ModeMetadataStore.Failure.scope }
        if let digest = record.outputSHA256 {
            guard digest.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil else { throw ModeMetadataStore.Failure.scope }
        }
        return record.outputSHA256
    }
    func append(_ record: LocalSignRecord) throws {
        var records = try load()
        if let previous = records.first(where: { $0.id == record.id }) {
            guard previous == record else { throw ModeMetadataStore.Failure.scope }
            return
        }
        records.append(record)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        #if os(iOS)
        try JSONEncoder().encode(records).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try JSONEncoder().encode(records).write(to: file, options: .atomic)
        #endif
    }
}

/// Manual signing publication checkpoint. Contains metadata only, no identity,
/// profile bytes, session, password, or private key. Never triggers signing.
struct ManualPublicationStore: Sendable {
    let directory: URL
    private func path(_ id: UUID) -> URL { directory.appendingPathComponent(id.uuidString + ".json") }
    static func valid(_ r: LocalSignRecord) -> Bool {
        func hash(_ v: String?) -> Bool { v?.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil }
        return (r.personalRecordID == nil || r.personalRecordID == r.id) && r.outputName == r.id.uuidString + ".experimental.ipa" &&
            !r.sourceName.isEmpty && !r.sourceName.contains("/") && !r.sourceName.contains("\\") &&
            r.status == "artifact_created_unverified" && !r.bundleIDs.isEmpty &&
            hash(r.sourceSHA256) && hash(r.outputSHA256)
    }
    /// A focused installation receipt must match the original publication, not
    /// merely its filename. Unknown or incomplete identity never widens scope.
    static func recoveryScope(_ records: [LocalSignRecord], recordID: UUID?, receiptName: String? = nil, receiptDigest: String? = nil, receiptComponents: [String]? = nil) -> [LocalSignRecord] {
        let hasReceipt = receiptName != nil || receiptDigest != nil || receiptComponents != nil
        return records.filter { r in
            guard Self.valid(r), recordID == nil || r.id == recordID else { return false }
            guard hasReceipt else { return true }
            guard let receiptName, let receiptDigest, let receiptComponents,
                  !receiptComponents.isEmpty, Set(receiptComponents).count == receiptComponents.count else { return false }
            return r.outputName == receiptName && r.outputSHA256 == receiptDigest && r.bundleIDs == receiptComponents
        }
    }
    func stage(_ r: LocalSignRecord) throws {
        guard Self.valid(r) else { throw ModeMetadataStore.Failure.scope }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(r)
        let temp = directory.appendingPathComponent(".pending-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        #if os(iOS)
        try data.write(to: temp, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: temp, options: .atomic)
        #endif
        try FileManager.default.moveItem(at: temp, to: path(r.id))
    }
    func pending() throws -> [LocalSignRecord] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles]).filter { $0.pathExtension == "json" }.map { url in
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard values.isRegularFile == true, values.isSymbolicLink == false, let size = values.fileSize, size <= 128 * 1024 else { throw ModeMetadataStore.Failure.scope }
            let r = try JSONDecoder().decode(LocalSignRecord.self, from: Data(contentsOf: url))
            guard Self.valid(r), url.lastPathComponent == path(r.id).lastPathComponent else { throw ModeMetadataStore.Failure.scope }
            return r
        }.sorted { $0.created < $1.created }
    }
    func remove(_ r: LocalSignRecord) throws {
        let url = path(r.id)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        guard try JSONDecoder().decode(LocalSignRecord.self, from: Data(contentsOf: url)) == r else { throw ModeMetadataStore.Failure.scope }
        try FileManager.default.removeItem(at: url)
    }
}

// A share inbox is a temporary transfer spool, not a second library. A POST
// with unknown outcome is never silently retried or moved to another server.
struct ShareUploadLedger {
    struct Entry: Codable, Equatable { let scope: String; var state: String }
    let file: URL
    func load() throws -> [String: Entry] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [:] }
        return try JSONDecoder().decode([String: Entry].self, from: Data(contentsOf: file))
    }
    func record(id: String, scope: String, state: String) throws {
        guard UUID(uuidString: id) != nil, ["queued", "sending", "confirmed", "unknown"].contains(state),
              scope == "unassigned" || scope.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil else { throw ModeMetadataStore.Failure.scope }
        var records = try load()
        if let old = records[id] {
            guard old.scope == scope || (old.scope == "unassigned" && old.state == "queued" && state == "sending") else { throw ModeMetadataStore.Failure.scope }
            let allowed = (old.state == "queued" && state == "sending") ||
                (old.state == "sending" && ["confirmed", "unknown"].contains(state))
            guard allowed else { throw ModeMetadataStore.Failure.scope }
        } else { guard state == "queued" || state == "sending" else { throw ModeMetadataStore.Failure.scope } }
        records[id] = Entry(scope: scope, state: state)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(records).write(to: file, options: .atomic)
    }
}
