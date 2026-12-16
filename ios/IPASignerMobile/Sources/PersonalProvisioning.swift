import Foundation
import CryptoKit
import Security

/// This record represents an explicitly previewed source and target IDs. No
/// profile, certificate or installation is inferred from the plan itself.
struct PersonalSignRequest: Sendable {
    let accountAlias: String
    let source: URL
    let sourceSHA256: String
    let plan: PersonalProvisionPlan
    let device: String

    static func digest(_ file: URL) throws -> String {
        let info = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard info.isRegularFile == true, info.isSymbolicLink == false,
              let size = info.fileSize, size > 0, Int64(size) <= 4 * 1024 * 1024 * 1024 else { throw VaultError.unsafeSource }
        let stream = try FileHandle(forReadingFrom: file); defer { try? stream.close() }
        var hash = SHA256(); var count = 0
        while let bytes = try stream.read(upToCount: 1024 * 1024), !bytes.isEmpty {
            try Task.checkCancellation()
            count += bytes.count; guard count <= size else { throw VaultError.unsafeSource }
            hash.update(data: bytes)
        }
        guard count == size else { throw VaultError.unsafeSource }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
    static func preview(source: URL, accountAlias: String, team: String, remap: Bool, device: String) throws -> Self {
        guard source.pathExtension.lowercased() == "ipa", !source.lastPathComponent.hasSuffix(".experimental.ipa") else { throw VaultError.unsupported }
        let hash = try digest(source)
        let info = try ArchiveWorkbench.inspect(source)
        guard let main = info.bundleID else { throw ArchiveGuardError.missingApp }
        return .init(accountAlias: accountAlias, source: source, sourceSHA256: hash,
                     plan: try .make(ids: [main] + info.extensionIDs, team: team, remap: remap),
                     device: try PersonalProvisionPlan.normalizedDevice(device))
    }
    func freeze(in directory: URL) throws -> URL {
        let frozen = directory.appendingPathComponent("source.ipa")
        try FileManager.default.copyItem(at: source, to: frozen)
        guard try Self.digest(frozen) == sourceSHA256 else { throw VaultError.unsafeSource }
        let info = try ArchiveWorkbench.inspect(frozen)
        guard let main = info.bundleID,
              try PersonalProvisionPlan.make(ids: [main] + info.extensionIDs, team: plan.team, remap: plan.remap) == plan else { throw VaultError.unsafeSource }
        return frozen
    }
}

/// Only app-generated credentials live here. Imported P12 passwords are never
/// retained by this service. The random P12 password is device-only Keychain
/// material, not an Apple ID password. Certificate renewal never revokes an
/// existing remote certificate or discards previous local identities.
struct PersonalGeneratedCertificate: Codable, Sendable {
    let serial: String
    let digest: String
    let expiry: Date
    let p12: Data
    let passphrase: String
}
struct PersonalCertificateState: Codable {
    var creationPending = false
    var certificates: [PersonalGeneratedCertificate] = []
}
enum PersonalCertificateVault {
    enum Failure: LocalizedError {
        case storage, pending, mismatch
        var errorDescription: String? {
            switch self {
            case .storage: return "无法保存个人开发证书，请检查本机钥匙串。"
            case .pending: return "上次证书申请结果不明确；请先核对 Apple 账户证书。未自动重复申请或吊销。"
            case .mismatch: return "Apple 返回的证书或描述文件与当前账户、设备或组件不匹配。"
            }
        }
    }
    private static func query(alias: String, team: String) -> [String:Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "org.ipasigner.private.personal-identity.v1",
         kSecAttrAccount as String: alias + ":" + team]
    }
    static func load(alias: String, team: String) throws -> PersonalCertificateState {
        var q = query(alias: alias, team: team)
        q[kSecReturnData as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitOne
        var raw: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &raw)
        if status == errSecItemNotFound { return .init() }
        guard status == errSecSuccess, let data = raw as? Data else { throw Failure.storage }
        return try JSONDecoder().decode(PersonalCertificateState.self, from: data)
    }
    static func save(_ state: PersonalCertificateState, alias: String, team: String) throws {
        let data = try JSONEncoder().encode(state)
        let match = query(alias: alias, team: team)
        var entry = match; entry[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        entry[kSecValueData as String] = data
        let status = SecItemAdd(entry as CFDictionary, nil)
        if status == errSecDuplicateItem {
            guard SecItemUpdate(match as CFDictionary, [kSecValueData as String:data] as CFDictionary) == errSecSuccess else { throw Failure.storage }
        } else if status != errSecSuccess { throw Failure.storage }
    }
    static func randomPassphrase() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = bytes.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!) }
        guard status == errSecSuccess else { throw Failure.storage }
        return Data(bytes).base64EncodedString()
    }
}

/// Original Apple CMS bytes are retained as immutable per-operation records,
/// separate from manual profile sets. Never overwrite imported certificates,
/// a prior profile set or existing application/installation history.
struct PersonalProvisionRecord: Codable, Equatable, Sendable {
    let id: UUID
    let accountAlias: String
    let team: String
    let sourceName: String
    let sourceSHA256: String
    let sourceIDs: [String]
    let targetIDs: [String]
    let certificateSHA256: String
    let profiles: [Data]
    let earliestExpiry: Date
    let created: Date
    var outputName: String?
    var outputSHA256: String? = nil
    var deviceID: String? = nil
    var remap: Bool? = nil

    var installReference: PersonalInstallReference? {
        PersonalInstallReference.make(id: id, name: outputName, digest: outputSHA256)
    }
    static func load(_ id: UUID) throws -> Self {
        let root = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let record = try JSONDecoder().decode(Self.self, from: Data(contentsOf: root.appendingPathComponent("PersonalTeamProfiles/" + id.uuidString + ".json")))
        guard record.id == id else { throw VaultError.unsafeSource }
        return record
    }
    static func loadIfPresent(_ id: UUID) throws -> Self? {
        do { return try load(id) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { return nil }
    }

    func save() throws {
        let fm = FileManager.default
        var root = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("PersonalTeamProfiles", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        let info = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard info.isDirectory == true, info.isSymbolicLink == false else { throw VaultError.unsafeSource }
        var values = URLResourceValues(); values.isExcludedFromBackup = true; try root.setResourceValues(values)
        let data = try JSONEncoder().encode(self)
        try data.write(to: root.appendingPathComponent(id.uuidString + ".json"), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
