import Foundation

/// Local compatibility policy; the server remains authoritative for special apps.
enum NativeLocalPreset {
    typealias Failure = NativeSignatureFormat.Failure
    static let gestaltSource = "com.huami.gestultx"
    static let gestaltTarget = "com.deerma.gestaltx"
    static let gestaltSuffix = ".ShareExtension"
    static let gestaltGroup = "group.com.deerma.gestaltx"
    static let gestaltReleaseDigest = "0621b070cafacb2f1f83fad459697d02263e513b04d77b462da333c5b0a4e708"
    static let serverOnly: Set<String> = ["com.nssurge.inc.surge-ios", "com.deerma.surge", "com.tencent.qy.xin", "com.tencent.xin", "com.deerma.wechat", "com.zhosix.sidekite", "com.deerma.sidekite"]
    static func targetIDs(_ ids: [String]) -> [String] {
        guard ids.first == gestaltSource, Set(ids) == Set([gestaltSource, gestaltSource + gestaltSuffix]), ids.count == 2 else { return ids }
        return ids.map { $0 == gestaltSource ? gestaltTarget : gestaltTarget + gestaltSuffix }
    }
    static func requiresServer(_ ids: [String]) -> Bool {
        guard let main = ids.first else { return true }
        return serverOnly.contains(main) || (main == gestaltSource && targetIDs(ids) == ids) || main == gestaltTarget
    }
    static func mapping(ids: [String], digest: String) throws -> [String:String] {
        guard !requiresServer(ids) else { throw Failure.unsupported }
        if ids.first != gestaltSource { return [:] }
        guard digest == gestaltReleaseDigest else { throw Failure.unsupported }
        return Dictionary(uniqueKeysWithValues: zip(ids, targetIDs(ids)))
    }
    static func rewriteInfo(_ data: Data, original: String, target: String, extensionBundle: Bool) throws -> Data {
        let expected = extensionBundle ? gestaltSource + gestaltSuffix : gestaltSource
        let new = extensionBundle ? gestaltTarget + gestaltSuffix : gestaltTarget
        guard original == expected, target == new,
              var plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String:Any],
              plist["CFBundleIdentifier"] as? String == original else { throw Failure.unsupported }
        if extensionBundle {
            guard let ext = plist["NSExtension"] as? [String:Any], ext["NSExtensionPointIdentifier"] as? String == "com.apple.share-services" else { throw Failure.unsupported }
        }
        plist["CFBundleIdentifier"] = target
        return try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    }
    static func gestaltClaims(_ original: [String:Any], old: String, new: String, team: String) throws -> [String:Any] {
        guard [gestaltSource, gestaltSource+gestaltSuffix].contains(old), new == gestaltTarget + String(old.dropFirst(gestaltSource.count)) else { throw Failure.unsupported }
        // Preserve only reviewed source capabilities. No VPN, private entitlement or arbitrary keychain migration.
        let permitted: Set<String> = ["application-identifier", "com.apple.developer.team-identifier", "com.apple.security.application-groups", "keychain-access-groups", "get-task-allow"]
        guard Set(original.keys).isSubset(of: permitted) else { throw Failure.unsupported }
        if let groups = original["com.apple.security.application-groups"] {
            guard let list = groups as? [String], Set(list).isSubset(of: ["group.com.huami.gestultx"]) else { throw Failure.unsupported }
        }
        var result: [String:Any] = ["application-identifier":team+"."+new, "com.apple.developer.team-identifier":team, "com.apple.security.application-groups":[gestaltGroup]]
        if let keys = original["keychain-access-groups"] {
            guard let list = keys as? [String], let sourceTeam = original["com.apple.developer.team-identifier"] as? String, !list.isEmpty,
                  list.allSatisfy({ $0 == sourceTeam+"."+old }) else { throw Failure.unsupported }
            result["keychain-access-groups"] = [team+"."+new]
        }
        if original["get-task-allow"] != nil { result["get-task-allow"] = false }
        return result
    }
}

/// Ordinary personal-team apps only. A deterministic namespace is retained for
/// every version/refresh; existing special presets and manually imported P12
/// remain on their original path. No inferred App Groups or private rights.
struct PersonalProvisionPlan: Equatable, Sendable {
    let team: String
    let sourceIDs: [String]
    let targetIDs: [String]
    let remap: Bool
    var mapping: [String:String] { Dictionary(uniqueKeysWithValues: zip(sourceIDs, targetIDs)) }

    static func make(ids: [String], team: String, remap: Bool) throws -> Self {
        guard team.range(of: "^[A-Z0-9]{10}$", options: .regularExpression) != nil,
              let main = ids.first, ids.count <= 10, Set(ids).count == ids.count,
              ids.allSatisfy(validID), ids.dropFirst().allSatisfy({ $0.hasPrefix(main + ".") }),
              !NativeLocalPreset.requiresServer(ids), main != NativeLocalPreset.gestaltSource,
              main != "com.deerma.ipasigner.mobile" else { throw NativeSignatureFormat.Failure.unsupported }
        let ordered = [main] + ids.dropFirst().sorted()
        let target = remap ? ordered.map { "com.ipasigner.personal." + team.lowercased() + "." + $0 } : ordered
        guard target.allSatisfy(validID), Set(target).count == target.count else { throw NativeSignatureFormat.Failure.unsupported }
        return .init(team: team, sourceIDs: ordered, targetIDs: target, remap: remap)
    }
    private static func validID(_ id: String) -> Bool {
        id.utf8.count <= 255 && id.range(of: "^[A-Za-z0-9-]+(?:\\.[A-Za-z0-9-]+)+$", options: .regularExpression) != nil
    }
    static func normalizedDevice(_ raw: String) throws -> String {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard value.range(of: "^(?:[0-9A-F]{40}|[0-9A-F]{8}-[0-9A-F]{16})$", options: .regularExpression) != nil else { throw NativeSignatureFormat.Failure.malformed }
        return value
    }
    func rewriteInfo(_ data: Data, original: String, extensionBundle: Bool) throws -> Data {
        guard let target = mapping[original], var info = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String:Any],
              info["CFBundleIdentifier"] as? String == original else { throw NativeSignatureFormat.Failure.malformed }
        if extensionBundle {
            guard let ext = info["NSExtension"] as? [String:Any],
                  let point = ext["NSExtensionPointIdentifier"] as? String,
                  ["com.apple.share-services", "com.apple.ui-services"].contains(point) else { throw NativeSignatureFormat.Failure.unsupported }
        }
        info["CFBundleIdentifier"] = target
        return try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
    }
    /// Match real Apple-returned metadata, never a wildcard or an unrelated
    /// component/certificate. The effective expiry cannot exceed the certificate.
    func effectiveExpiry(component: String, profileTeam: String, profileAppID: String,
                         free: Bool, development: Bool, allDevices: Bool, devices: Set<String>,
                         selectedDevice: String, certificateHashes: Set<String>, certificateHash: String,
                         profileExpiry: Date, certificateExpiry: Date, now: Date = Date()) throws -> Date {
        guard targetIDs.contains(component), free, development, !allDevices,
              profileTeam == team, profileAppID == team + "." + component,
              devices.contains(selectedDevice), certificateHashes.contains(certificateHash),
              profileExpiry > now, certificateExpiry > now else { throw NativeSignatureFormat.Failure.unsupported }
        return min(profileExpiry, certificateExpiry)
    }
    static func claims(_ original: [String:Any], old: String, new: String, team: String, grants: [String:Any]) throws -> [String:Any] {
        // Free development profiles cannot be used to silently drop a source
        // app's requested capabilities. Only the standard app identity and its
        // own default Keychain group are remapped. Other rights stay requested
        // and must be authorized by the exact Apple profile.
        guard grants["get-task-allow"] as? Bool == true,
              grants["application-identifier"] as? String == team + "." + new,
              grants["com.apple.developer.team-identifier"] as? String == team else { throw NativeSignatureFormat.Failure.unsupported }
        var result = original
        if let keys = original["keychain-access-groups"] {
            guard let list = keys as? [String], let oldTeam = original["com.apple.developer.team-identifier"] as? String,
                  !list.isEmpty else { throw NativeSignatureFormat.Failure.unsupported }
            result["keychain-access-groups"] = list.map { $0 == oldTeam + "." + old ? team + "." + new : $0 }
        }
        result["application-identifier"] = team + "." + new
        result["com.apple.developer.team-identifier"] = team
        result["get-task-allow"] = true
        return try NativeEntitlementSeal.authorized(result, by: grants)
    }
}
