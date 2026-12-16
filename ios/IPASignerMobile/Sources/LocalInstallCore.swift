import Foundation

/// A user-exported Apple pairing record, distinct from the HTTP computer helper.
/// The XML contains device credentials. Persist ONLY in the device-only Keychain.
struct LocalApplePairing: Codable, Identifiable, Equatable {
    enum Kind: String, Codable { case lockdown, remote }
    let id: UUID
    let kind: Kind
    let xml: String
    var device: String?
    let importedAt: Date

    static let maximumBytes = 512 * 1024
    static func udid(_ raw: String) throws -> String {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard value.range(of: "^(?:[0-9A-F]{40}|[0-9A-F]{8}-[0-9A-F]{16})$", options: .regularExpression) != nil else { throw LocalInstallError.invalidPairing }
        return value
    }
    static func parse(_ data: Data) throws -> Self {
        guard !data.isEmpty, data.count <= maximumBytes,
              let fields = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String:Any] else { throw LocalInstallError.invalidPairing }
        func text(_ key: String) -> Bool { (fields[key] as? String).map { !$0.isEmpty } ?? false }
        func bytes(_ key: String) -> Bool { (fields[key] as? Data).map { !$0.isEmpty } ?? false }
        let lockdown = ["WiFiMACAddress", "SystemBUID", "HostID", "UDID"].allSatisfy(text) &&
            ["RootPrivateKey", "HostPrivateKey", "RootCertificate", "EscrowBag", "HostCertificate", "DeviceCertificate"].allSatisfy(bytes)
        let remote = ["private_key", "public_key"].allSatisfy(bytes) && text("identifier")
        guard lockdown != remote else { throw LocalInstallError.invalidPairing }
        let device = try lockdown ? udid(fields["UDID"] as! String) : nil
        let xmlData = try PropertyListSerialization.data(fromPropertyList: fields, format: .xml, options: 0)
        guard xmlData.count <= maximumBytes, let xml = String(data: xmlData, encoding: .utf8) else { throw LocalInstallError.invalidPairing }
        return .init(id: UUID(), kind: lockdown ? .lockdown : .remote, xml: xml, device: device, importedAt: Date())
    }
    mutating func bind(_ observed: String) throws {
        let actual = try Self.udid(observed)
        guard device == nil || device == actual else { throw LocalInstallError.wrongDevice }
        device = actual
    }
}

struct LocalPairingCollection: Codable {
    var entries: [LocalApplePairing] = []
    var selected: UUID?
    mutating func append(_ record: LocalApplePairing) {
        if let previous = entries.first(where: { $0.xml == record.xml }) { selected = previous.id; return }
        entries.append(record); selected = record.id
    }
    mutating func bindSelected(_ observed: String) throws {
        guard let index = entries.firstIndex(where: { $0.id == selected }) else { throw LocalInstallError.invalidPairing }
        try entries[index].bind(observed)
    }
}

enum LocalInstallError: LocalizedError {
    case invalidPairing, wrongDevice, connection, storage, busy, invalidArtifact, capacity, unresolved, notAuthorized
    var errorDescription: String? {
        switch self {
        case .invalidPairing: return "请选择由本人授权设备生成的有效 Apple 配对文件。"
        case .wrongDevice: return "连接设备与已绑定设备不一致，未提交安装。"
        case .connection: return "本机连接不可用，请连接外部 LocalDevVPN 并保持 Wi-Fi 可用。"
        case .storage: return "无法读取或保存安装记录。"
        case .busy: return "已有本机安装任务执行中。"
        case .invalidArtifact: return "签名产物已更改或组件授权不完整。"
        case .capacity: return "当前本机安装传输上限 4 GiB；也受设备空间与 iOS 限制。"
        case .unresolved: return "上次安装结果待确认，未重复提交。"
        case .notAuthorized: return "当前设备未获得所有组件的有效描述文件授权。"
        }
    }
}

struct LocalInstallRecord: Codable, Identifiable, Equatable, Sendable {
    enum State: String, Codable, Sendable { case transferring, transferFailed, installing, acknowledged, observed, unknown, reviewed }
    let id: UUID
    let artifactName: String
    let artifactSHA256: String
    let bundleIDs: [String]
    let team: String
    let device: String
    let profileSHA256: [String]
    let profileExpiry: Date
    let created: Date
    var state: State
    var acknowledgedAt: Date?
    var build: String? = nil
    var personalRecordID: UUID? = nil
    var finishedAt: Date?
    var unresolved: Bool { [.installing, .acknowledged, .unknown].contains(state) }
    var inFlight: Bool { state == .transferring || state == .installing }
    /// Read-only history lookup. An operation ID is not an authorization to
    /// retry, and a duplicate ID cannot identify a single journal receipt.
    static func exactHistoryRecord(operationID: UUID, artifactName: String? = nil, records: [Self]) -> Self? {
        let matches = records.filter { $0.id == operationID }
        guard matches.count == 1, let record = matches.first,
              artifactName.map({ $0 == record.artifactName }) ?? true else { return nil }
        return record
    }
    /// Workbench actions describe the durable state, never a live device result.
    var needsAttention: Bool { unresolved || inFlight || state == .transferFailed }
    static func attentionRecords(_ records: [Self]) -> [Self] {
        records.filter(\.needsAttention).sorted {
            if $0.created != $1.created { return $0.created > $1.created }
            return $0.id.uuidString < $1.id.uuidString
        }
    }
    /// A historical pre-submit retry may not overwrite a newer device/app
    /// operation. Tie timestamps conservatively block rather than guess order.
    func permitsRetry(in records: [LocalInstallRecord]) -> Bool {
        state == .transferFailed && Self.exactHistoryRecord(operationID: id, records: records) == self && !records.contains { other in
            other.id != id && other.device == device && other.bundleIDs.first == bundleIDs.first &&
            other.created >= created && other.state != .transferFailed
        }
    }
    /// Exact operation linkage for renewal history. A missing installation can
    /// mean an Apple-side operation stopped before device submission; a conflict
    /// is never treated as absence or as an installation success.
    static func renewalRecord(operationID: UUID, device: String?, team: String?, bundleIDs: [String], records: [Self]) throws -> Self? {
        let matches = records.filter { $0.id == operationID }
        guard !matches.isEmpty else { return nil }
        guard matches.count == 1, let record = matches.first, let device, let team,
              record.device == device, record.team == team, record.bundleIDs == bundleIDs,
              record.personalRecordID != nil else { throw LocalInstallError.unresolved }
        return record
    }
    var stagingID: String { "ipasigner-" + id.uuidString }
    var permitsStagingCleanup: Bool { [.transferFailed, .acknowledged, .observed].contains(state) }
    static func begin(id: UUID = UUID(), name: String, digest: String, bundleIDs: [String], team: String, device: String, profiles: [String], expiry: Date, now: Date = Date()) throws -> Self {
        func hash(_ value: String) -> Bool { value.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil }
        guard !name.hasPrefix("."), !name.contains("/"), !name.contains("\\"), name.lowercased().hasSuffix(".ipa"),
              hash(digest), !bundleIDs.isEmpty, bundleIDs.count <= 32, Set(bundleIDs).count == bundleIDs.count,
              bundleIDs.allSatisfy({ $0.range(of: "^[A-Za-z0-9_-]+(?:\\.[A-Za-z0-9_-]+)+$", options: .regularExpression) != nil }),
              team.range(of: "^[A-Z0-9]{10}$", options: .regularExpression) != nil,
              profiles.count == bundleIDs.count, Set(profiles).count == profiles.count, profiles.allSatisfy(hash), expiry > now else { throw LocalInstallError.invalidArtifact }
        return .init(id: id, artifactName: name, artifactSHA256: digest, bundleIDs: bundleIDs, team: team, device: try LocalApplePairing.udid(device), profileSHA256: profiles.sorted(), profileExpiry: expiry, created: now, state: .transferring)
    }
    mutating func move(_ next: State, now: Date = Date()) throws {
        switch (state, next) {
        case (.transferring, .transferFailed), (.transferring, .installing), (.installing, .unknown), (.installing, .acknowledged), (.acknowledged, .observed), (.acknowledged, .reviewed), (.unknown, .reviewed), (.installing, .reviewed): break
        default: throw LocalInstallError.unresolved
        }
        if next == .acknowledged { acknowledgedAt = now }
        if next != .installing { finishedAt = now }
        state = next
    }
    /// A completed installation command AND matching installed app metadata AND
    /// every expected CMS byte digest from the device are needed. This is not a
    /// launch test or independent inspection of the app's embedded profile.
    mutating func observe(device observedDevice: String, appMatches: Bool, profiles: Set<String>, now: Date = Date()) throws {
        guard state == .acknowledged, acknowledgedAt != nil, try LocalApplePairing.udid(observedDevice) == device,
              appMatches, Set(profileSHA256).isSubset(of: profiles), profileExpiry > now else { throw LocalInstallError.unresolved }
        try move(.observed, now: now)
    }
}

struct LocalInstallJournal {
    let file: URL
    func load() throws -> [LocalInstallRecord] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        return try JSONDecoder().decode([LocalInstallRecord].self, from: Data(contentsOf: file))
    }
    /// Only invoke when no local installer owns the journal. A crash before
    /// the durable installing marker cannot have submitted an install command.
    /// A crash after that marker is uncertain, never a successful receipt.
    @discardableResult func recoverInterrupted(now: Date = Date()) throws -> [LocalInstallRecord] {
        var values = try load()
        guard Set(values.map(\.id)).count == values.count else { throw LocalInstallError.unresolved }
        var changed = false
        for index in values.indices {
            switch values[index].state {
            case .transferring: try values[index].move(.transferFailed, now: now); changed = true
            case .installing: try values[index].move(.unknown, now: now); changed = true
            default: break
            }
        }
        if changed { try save(values) }
        return values
    }
    func begin(_ record: LocalInstallRecord) throws {
        var values = try load()
        guard record.state == .transferring,
              !values.contains(where: { $0.id == record.id || ($0.device == record.device && $0.bundleIDs.first == record.bundleIDs.first && ($0.unresolved || $0.inFlight)) }) else { throw LocalInstallError.unresolved }
        values.append(record); try save(values)
    }
    func update(_ record: LocalInstallRecord) throws {
        var values = try load()
        guard values.filter({ $0.id == record.id }).count == 1,
              let index = values.firstIndex(where: { $0.id == record.id }), values[index].artifactSHA256 == record.artifactSHA256,
              values[index].device == record.device, values[index].bundleIDs == record.bundleIDs,
              values[index].profileSHA256 == record.profileSHA256, values[index].profileExpiry == record.profileExpiry,
              values[index].team == record.team, values[index].build == record.build, values[index].personalRecordID == record.personalRecordID,
              values[index].artifactName == record.artifactName, values[index].created == record.created else { throw LocalInstallError.storage }
        let previous = values[index]
        if previous == record { return } // Idempotent journal retry only.
        // Recreate the requested transition from the durable state. Reject
        // stale writes and changes to acknowledgement or completion timestamps.
        var expected = previous
        guard previous.state != record.state else { throw LocalInstallError.unresolved }
        if record.state == .installing {
            try expected.move(.installing)
        } else {
            guard let end = record.finishedAt, end >= previous.created,
                  previous.finishedAt.map({ end >= $0 }) ?? true else { throw LocalInstallError.storage }
            try expected.move(record.state, now: end)
        }
        guard expected == record else { throw LocalInstallError.storage }
        values[index] = record; try save(values)
    }
    /// Persist the device-side manual review before clearing the renewal-side
    /// pending marker. If that second save fails, this step is idempotent.
    /// An observed receipt remains unchanged even when the user explicitly
    /// pauses a renewal whose result cannot be adopted (e.g. expired grant).
    func acknowledgeRenewalReview(operationID: UUID, device: String?, team: String?, bundleIDs: [String], now: Date = Date()) throws {
        guard var record = try LocalInstallRecord.renewalRecord(operationID: operationID, device: device, team: team,
                                                               bundleIDs: bundleIDs, records: load()) else { return }
        switch record.state {
        case .reviewed, .transferFailed, .observed: return
        case .transferring: throw LocalInstallError.busy
        case .installing, .acknowledged, .unknown:
            try record.move(.reviewed, now: now)
            try update(record)
        }
    }
    private func save(_ values: [LocalInstallRecord]) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        #if os(iOS)
        try JSONEncoder().encode(values).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try JSONEncoder().encode(values).write(to: file, options: .atomic)
        #endif
    }
}
