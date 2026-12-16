import Foundation

/// Exact bundle identity groups versions. Unknown/malformed identities never
/// merge, even when display names or version strings are identical.
struct ApplicationVersionGroup<Item: Identifiable>: Identifiable where Item.ID == String {
    let id: String
    let bundleID: String?
    let items: [Item]
    var representative: Item { items[0] }
}

enum ApplicationVersionCatalog {
    static func validBundleID(_ value: String?) -> String? {
        guard let value, value.count <= 255,
              value.range(of: "\\A[A-Za-z0-9_-]+(?:\\.[A-Za-z0-9_-]+)+\\z", options: .regularExpression) != nil else { return nil }
        return value
    }
    static func groups<Item: Identifiable>(_ items: [Item], identity: (Item) -> String?) -> [ApplicationVersionGroup<Item>] where Item.ID == String {
        var keys: [String] = []
        var rows: [String:[Item]] = [:]
        var identities: [String:String] = [:]
        for item in items {
            let bundle = validBundleID(identity(item))
            let key = bundle.map { "bundle:" + $0 } ?? "item:" + item.id
            if rows[key] == nil { keys.append(key); rows[key] = []; identities[key] = bundle }
            rows[key]?.append(item)
        }
        return keys.compactMap { key in
            guard let items = rows[key], !items.isEmpty else { return nil }
            return ApplicationVersionGroup(id:key,bundleID:identities[key],items:items)
        }
    }
}

/// Comparison is metadata only, not code-signing or installed-byte evidence.
enum ApplicationVersionOrder: Equatable {
    case older, same, newer, unknown
    static func compare(_ candidate: String?, _ installed: String?) -> Self {
        guard let candidate, let installed, !candidate.isEmpty, !installed.isEmpty else { return .unknown }
        if candidate == installed { return .same }
        // Do not guess ordering of prereleases or arbitrary vendor strings.
        func components(_ text: String) -> [String]? {
            guard text.count <= 160 else { return nil }
            let parts = text.split(separator:".",omittingEmptySubsequences:false)
            guard !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }) else { return nil }
            return parts.map { part in
                let trimmed = part.drop(while: { $0 == "0" })
                return trimmed.isEmpty ? "0" : String(trimmed)
            }
        }
        guard let left = components(candidate), let right = components(installed) else { return .unknown }
        for i in 0..<max(left.count,right.count) {
            let a = i < left.count ? left[i] : "0", b = i < right.count ? right[i] : "0"
            if a == b { continue }
            if a.count != b.count { return a.count < b.count ? .older : .newer }
            return a < b ? .older : .newer
        }
        return .same
    }
}

struct DeviceVersionEvidence {
    let observedAt: Date?
    let applications: [LocalDeviceApplication]
    let queryAvailable: Bool
    init(snapshot: LocalDeviceAppSnapshot?, selected: UUID?, identities: Set<String>) {
        let targets = Set(identities.compactMap { ApplicationVersionCatalog.validBundleID($0) })
        guard let snapshot, let selected, snapshot.pairingID == selected, !targets.isEmpty else {
            observedAt = nil; applications = []; queryAvailable = false; return
        }
        observedAt = snapshot.observedAt
        applications = snapshot.apps.filter { targets.contains($0.id) }
        queryAvailable = true
    }
    /// Only a unique exact Bundle ID from the selected pairing is usable.
    /// A corrupt persisted snapshot with duplicate identities is not a match.
    func exactApplication(identity: String) -> LocalDeviceApplication? {
        guard queryAvailable else { return nil }
        let matches = applications.filter { $0.id == identity }
        return matches.count == 1 ? matches.first : nil
    }
    var summary: String {
        guard queryAvailable else { return "已安装版本待查询" }
        guard !applications.isEmpty else { return "配对设备快照未发现" }
        return applications.map { app in
            let build = app.build.map { " (Build " + $0 + ")" } ?? ""
            return app.id + " · " + (app.version.map { "v" + $0 } ?? "版本未知") + build
        }.joined(separator:"\n")
    }
    // Strictly compare the same installed Bundle ID. A missing or stale
    // snapshot must never produce an update claim for a different device.
    func hasNewerVersion(identity: String, version: String?, build: String?, now: Date = Date(), maximumAge: TimeInterval = 86400) -> Bool {
        guard queryAvailable, let observedAt, now.timeIntervalSince(observedAt) >= 0,
              now.timeIntervalSince(observedAt) <= maximumAge,
              let app = exactApplication(identity: identity) else { return false }
        switch ApplicationVersionOrder.compare(version,app.version) {
        case .newer: return true
        case .same: return ApplicationVersionOrder.compare(build,app.build) == .newer
        case .older,.unknown: return false
        }
    }
    func comparison(identity: String, version: String?, build: String?) -> String {
        guard queryAvailable else { return "待查询设备" }
        guard let app = exactApplication(identity: identity) else { return "快照未发现唯一 Bundle ID" }
        switch ApplicationVersionOrder.compare(version,app.version) {
        case .older: return "较设备快照版本旧"
        case .newer: return "较设备快照版本新"
        case .unknown: return "版本无法比较"
        case .same:
            guard let build, let installedBuild = app.build, !build.isEmpty, !installedBuild.isEmpty else { return "版本号相同 · Build 未核对" }
            switch ApplicationVersionOrder.compare(build,installedBuild) {
            case .same: return "版本号与 Build 相同"
            case .older: return "版本号相同 · Build 较旧"
            case .newer: return "版本号相同 · Build 较新"
            case .unknown: return "版本号相同 · Build 无法比较"
            }
        }
    }
}
