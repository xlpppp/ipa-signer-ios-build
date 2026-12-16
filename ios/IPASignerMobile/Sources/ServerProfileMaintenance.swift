import Foundation

struct ProfileMaintenanceState: Decodable { let profile_id: String; let revision: String }
struct ProfileMaintenanceReceipt: Decodable { let profile_id: String; let revision: String; let updated: [String]; let state: String }
struct ProfileUploadBody {
    let data: Data
    let contentType: String
    static func make(revision: String, uploads: [String: Data]) throws -> Self {
        guard revision.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil,
              (1...16).contains(uploads.count), uploads.allSatisfy({ k,v in
                  (k == "main" || k.range(of: "^[0-9a-f]{32}$", options: .regularExpression) != nil) && (1...2_097_152).contains(v.count)
              }) else { throw Failure.invalid }
        let boundary = "IPASigner-" + UUID().uuidString
        var body = Data()
        func append(_ s: String) { body.append(Data(s.utf8)) }
        for (key,value) in [("revision",revision),("approve","yes")] {
            append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(key)\"\r\n\r\n\(value)\r\n")
        }
        for key in uploads.keys.sorted() {
            append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(key)\"; filename=\"profile.mobileprovision\"\r\nContent-Type: application/octet-stream\r\n\r\n")
            body.append(uploads[key]!); append("\r\n")
        }
        append("--\(boundary)--\r\n")
        return .init(data:body, contentType:"multipart/form-data; boundary=" + boundary)
    }
    enum Failure: LocalizedError { case invalid; var errorDescription: String? { "描述文件无效，单个文件最多 2 MiB，每次最多 16 份。" } }
}
struct ServerVersionSource: Decodable, Identifiable {
    let id: String; let title: String; let bundle_id: String; let version: String; let created_at: String
}
struct ServerVersionJob: Decodable, Identifiable {
    let id: String; let app_id: String; let status: String; let created_at: String; let finished_at: String?
    let version: String; let source_version: String; let bundle_id: String
    let build: String? // HF20+ additive field; old servers omit it.
    let artifact_available: Bool? // HF21 additive; never assume old metadata proves a present file.
}
struct ServerVersionHistory: Decodable {
    let app_id: String; let sources: [ServerVersionSource]; let sources_truncated: Bool; let jobs: [ServerVersionJob]; let next_cursor: String?
}

struct ServerPluginUploadReceipt: Decodable {
    let app_id: String; let id: String; let sha256: String; let size_bytes: Int64; let state: String
    func matches(appID: String, digest: String) -> Bool {
        app_id == appID && id.range(of: "^[A-Za-z0-9_-]{1,128}$", options: .regularExpression) != nil &&
        digest.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil && sha256 == digest &&
        (4...268_435_456).contains(size_bytes) && state == "PRESENT"
    }
}

/// Explicit review of up to five existing configurations. Each server replacement
/// is a separate transaction; after an unknown outcome the caller stops the batch.
struct BatchProfileDraft {
    static let maxConfigurations = 5
    static let maxBytes = 32 * 1024 * 1024
    struct Entry {
        let profileID: String
        let revision: String
        let allowedSlots: Set<String>
        var uploads: [String: Data] = [:]
        var names: [String: String] = [:]
    }
    private(set) var entries: [Entry] = []
    var totalBytes: Int { entries.reduce(0) { sum, entry in sum + entry.uploads.values.reduce(0) { $0 + $1.count } } }
    var ready: [Entry] { entries.filter { !$0.uploads.isEmpty } }
    enum Failure: LocalizedError {
        case invalid
        var errorDescription: String? { "最多审核 5 个配置，每份描述文件最多 2 MiB，本批合计最多 32 MiB；请核对配置和文件。" }
    }
    mutating func review(profileID: String, revision: String, extensionIDs: [String]) throws {
        guard entries.count < Self.maxConfigurations, !entries.contains(where: { $0.profileID == profileID }),
              profileID.range(of: "^[0-9a-f]{32}$", options: .regularExpression) != nil,
              revision.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil,
              extensionIDs.count <= 15, Set(extensionIDs).count == extensionIDs.count,
              extensionIDs.allSatisfy({ $0.range(of: "^[0-9a-f]{32}$", options: .regularExpression) != nil }) else { throw Failure.invalid }
        entries.append(.init(profileID: profileID, revision: revision, allowedSlots: Set(extensionIDs + ["main"])))
    }
    mutating func stage(profileID: String, slot: String, data: Data, name: String) throws {
        guard let i = entries.firstIndex(where: { $0.profileID == profileID }), entries[i].allowedSlots.contains(slot),
              (1...2_097_152).contains(data.count), !name.isEmpty,
              totalBytes - (entries[i].uploads[slot]?.count ?? 0) + data.count <= Self.maxBytes else { throw Failure.invalid }
        entries[i].uploads[slot] = data; entries[i].names[slot] = name
    }
    mutating func unstage(profileID: String, slot: String) {
        if let i = entries.firstIndex(where: { $0.profileID == profileID }) { entries[i].uploads.removeValue(forKey: slot); entries[i].names.removeValue(forKey: slot) }
    }
    mutating func remove(profileID: String) { entries.removeAll { $0.profileID == profileID } }
    mutating func clear() { entries.removeAll() }
}
