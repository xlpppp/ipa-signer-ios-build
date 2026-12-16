import Foundation

/// Local, opt-in ordinary signing parameters. No identity, credentials, grants,
/// plugin IDs, target Bundle ID, device UDID or destructive options are stored.
struct SavedSigningScheme: Codable, Equatable, Identifiable {
    let name: String
    private let displayName: String
    private let minimumIOS: String
    private let fileAccess: String
    private let itunesSharing: String
    private let proMotion: String
    private let ipadFullscreen: String
    private let forceLocalizedName: Bool
    private let sha256Only: Bool
    var id: String { name }

    init(name: String, choices: ServerManualChoices) throws {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean.count <= 40, !clean.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              !choices.groupSigning, !choices.vpnRebundle, !choices.vpnMinimal else { throw SchemeError.invalid }
        self.name = clean
        displayName = choices.displayName; minimumIOS = choices.minimumIOS
        fileAccess = choices.fileAccess; itunesSharing = choices.itunesSharing
        proMotion = choices.proMotion; ipadFullscreen = choices.ipadFullscreen
        forceLocalizedName = choices.forceLocalizedName; sha256Only = choices.sha256Only
        _ = try reviewedChoices()
    }

    func reviewedChoices() throws -> ServerManualChoices {
        guard !name.isEmpty, name.count <= 40, name == name.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { throw SchemeError.invalid }
        var result = ServerManualChoices()
        result.displayName = displayName; result.minimumIOS = minimumIOS
        result.fileAccess = fileAccess; result.itunesSharing = itunesSharing
        result.proMotion = proMotion; result.ipadFullscreen = ipadFullscreen
        result.forceLocalizedName = forceLocalizedName; result.sha256Only = sha256Only
        _ = try result.fields(hasExtensions: false)
        return result
    }

    enum SchemeError: LocalizedError {
        case invalid, limit, corrupt
        var errorDescription: String? {
            switch self {
            case .invalid: return "仅支持普通签名方案，名称须为 1–40 字符。"
            case .limit: return "每个应用最多保存 8 个方案，请先删除不需要的方案。"
            case .corrupt: return "本机方案数据无法读取，未覆盖原有数据。"
            }
        }
    }
}

struct SavedSigningSchemeStore {
    private let defaults: UserDefaults
    private let key: String
    init(server: URL, bundleID: String, defaults: UserDefaults = .standard) throws {
        guard let origin = ServerAddress.normalized(server.absoluteString), let host = origin.host,
              bundleID.count <= 200, bundleID.range(of: "^[A-Za-z0-9_-]+(?:[.][A-Za-z0-9_-]+)+$", options: .regularExpression) != nil else {
            throw SavedSigningScheme.SchemeError.invalid
        }
        self.defaults = defaults
        // Canonical HTTPS host/port + exact bundle ID. New sessions on the same
        // single-admin server can reuse local choices; other servers cannot.
        key = "ipa.signing-schemes.v1." + Data("\(host):\(origin.port ?? 443)\n\(bundleID)".utf8).base64EncodedString()
    }
    func list() throws -> [SavedSigningScheme] {
        guard let raw = defaults.object(forKey: key) else { return [] }
        guard let data = raw as? Data, data.count <= 65536,
              let values = try? JSONDecoder().decode([SavedSigningScheme].self, from: data),
              values.count <= 8, Set(values.map(\.name)).count == values.count else { throw SavedSigningScheme.SchemeError.corrupt }
        do { for value in values { _ = try value.reviewedChoices() } }
        catch { throw SavedSigningScheme.SchemeError.corrupt }
        return values.sorted { $0.name < $1.name }
    }
    func save(_ value: SavedSigningScheme) throws -> [SavedSigningScheme] {
        _ = try value.reviewedChoices()
        var values = try list().filter { $0.name != value.name }
        guard values.count < 8 else { throw SavedSigningScheme.SchemeError.limit }
        values.append(value)
        return try write(values)
    }
    func remove(name: String) throws -> [SavedSigningScheme] {
        try write(list().filter { $0.name != name })
    }
    private func write(_ values: [SavedSigningScheme]) throws -> [SavedSigningScheme] {
        let sorted = values.sorted { $0.name < $1.name }
        if sorted.isEmpty { defaults.removeObject(forKey: key) }
        else { defaults.set(try JSONEncoder().encode(sorted), forKey: key) }
        return sorted
    }
}
