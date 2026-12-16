import Foundation

/// Only public application metadata is retained from the paired device. No
/// container paths, account details, pairing files or raw profiles are cached.
struct LocalDeviceApplication: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let version: String?
    let build: String?
    let applicationID: String?

    init?(fields: [String:String]) {
        guard let id = fields["bundleID"], id.count <= 255,
              id.range(of: "^[A-Za-z0-9_-]+(?:\\.[A-Za-z0-9_-]+)+$", options:.regularExpression) != nil else { return nil }
        func clean(_ value: String?, limit: Int = 160) -> String? {
            guard let value else { return nil }
            let result = String(value.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }).trimmingCharacters(in:.whitespacesAndNewlines)
            return result.isEmpty ? nil : String(result.prefix(limit))
        }
        self.id = id
        name = clean(fields["name"]) ?? id
        version = clean(fields["version"]); build = clean(fields["build"])
        if let identity = fields["applicationID"], identity.count == 11 + id.count,
           identity.hasSuffix("."+id), identity.prefix(10).range(of:"^[A-Z0-9]{10}$",options:.regularExpression) != nil {
            applicationID = identity
        } else { applicationID = nil }
    }
}

struct LocalDeviceProfileSummary: Codable, Equatable, Sendable {
    let applicationID: String
    let sha256: String
    let expiry: Date
}

struct LocalDeviceAppSnapshot: Codable, Equatable, Sendable {
    let pairingID: UUID
    let device: String
    let observedAt: Date
    let apps: [LocalDeviceApplication]
    // nil means query unavailable; [] means the query returned no matching grants.
    let profiles: [LocalDeviceProfileSummary]?

    static func make(pairingID: UUID, device: String, fields: [[String:String]], profiles: [LocalDeviceProfileSummary]?, at: Date = Date()) throws -> Self {
        guard fields.count <= 10_000 else { throw LocalInstallError.invalidArtifact }
        let apps = fields.compactMap(LocalDeviceApplication.init(fields:))
        guard Set(apps.map(\.id)).count == apps.count else { throw LocalInstallError.invalidArtifact }
        return .init(pairingID:pairingID, device:try LocalApplePairing.udid(device), observedAt:at,
                     apps:apps.sorted { ($0.name.localizedStandardCompare($1.name) == .orderedAscending) || ($0.name.localizedStandardCompare($1.name) == .orderedSame && $0.id < $1.id) }, profiles:profiles)
    }
    func history(for app: LocalDeviceApplication, records: [LocalInstallRecord]) -> [LocalInstallRecord] {
        records.filter { $0.device == device && $0.bundleIDs.first == app.id }.sorted { $0.created > $1.created }
    }
    /// Latest device-scoped submitted operation, not just any historical success.
    /// Transfer-only failures cannot have replaced the installed application.
    func matchedReceipt(for app: LocalDeviceApplication, records: [LocalInstallRecord]) -> LocalInstallRecord? {
        let submitted = history(for:app,records:records).filter { ![.transferring,.transferFailed].contains($0.state) }
        guard let profiles, let record = submitted.first,
              submitted.filter({ $0.created == record.created }).count == 1,
              record.state == .observed, let acknowledged = record.acknowledgedAt, acknowledged <= observedAt,
              let finished = record.finishedAt, finished <= observedAt, let build = record.build, !build.isEmpty,
              app.applicationID == record.team+"."+app.id, app.build == build,
              record.profileExpiry > observedAt else { return nil }
        let identities = Set(record.bundleIDs.map { record.team + "." + $0 })
        let digests = Set(record.profileSHA256)
        guard identities.count == record.bundleIDs.count, digests.count == record.bundleIDs.count else { return nil }
        let matching = profiles.filter { identities.contains($0.applicationID) && digests.contains($0.sha256) && $0.expiry >= record.profileExpiry }
        guard Set(matching.map(\.applicationID)) == identities, Set(matching.map(\.sha256)) == digests,
              identities.allSatisfy({ identity in Set(matching.filter { $0.applicationID == identity }.map(\.sha256)).count == 1 }),
              digests.allSatisfy({ digest in Set(matching.filter { $0.sha256 == digest }.map(\.applicationID)).count == 1 }) else { return nil }
        return record
    }
    func grants(for app: LocalDeviceApplication) -> [LocalDeviceProfileSummary] {
        guard let identity = app.applicationID else { return [] }
        return (profiles ?? []).filter { $0.applicationID == identity }.sorted { $0.expiry > $1.expiry }
    }
}

struct LocalAppCatalogStore {
    let directory: URL
    func load(pairingID: UUID) throws -> LocalDeviceAppSnapshot? {
        let file = directory.appendingPathComponent(pairingID.uuidString+".json")
        guard FileManager.default.fileExists(atPath:file.path) else { return nil }
        let snapshot = try JSONDecoder().decode(LocalDeviceAppSnapshot.self,from:Data(contentsOf:file))
        guard snapshot.pairingID == pairingID else { throw LocalInstallError.storage }
        return snapshot
    }
    func save(_ snapshot: LocalDeviceAppSnapshot) throws {
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        #if os(iOS)
        var protected = directory
        var values = URLResourceValues(); values.isExcludedFromBackup = true; try protected.setResourceValues(values)
        try JSONEncoder().encode(snapshot).write(to:directory.appendingPathComponent(snapshot.pairingID.uuidString+".json"),options:[.atomic,.completeFileProtectionUntilFirstUserAuthentication])
        #else
        try JSONEncoder().encode(snapshot).write(to:directory.appendingPathComponent(snapshot.pairingID.uuidString+".json"),options:.atomic)
        #endif
    }
}

/// A newer manually submitted install must not be overwritten by the previous
/// renewal source, even before the user opens the application catalog.
extension LocalRenewalPlan {
    func requiresInstallAdoption(records: [LocalInstallRecord]) -> Bool {
        guard let binding = personal, let main = bundleIDs.first else { return false }
        let submitted = records.filter { $0.device == binding.deviceID && $0.bundleIDs.first == main && ![.transferring,.transferFailed].contains($0.state) }
        guard let latest = submitted.max(by:{$0.created < $1.created}) else { return false }
        // An unknown/reviewed installation cannot be treated as the old version.
        guard submitted.filter({ $0.created == latest.created }).count == 1, latest.state == .observed else { return true }
        return attempts.last(where:{$0.state == .installed})?.id != latest.id
    }
}
