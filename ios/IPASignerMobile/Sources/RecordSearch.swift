import Foundation

/// Read-only filtering of loaded records. No server mutation or implicit action.
enum RecordSearch {
    static func matches(_ query: String, fields: [String]) -> Bool {
        let terms = query.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        return terms.allSatisfy { term in fields.contains { $0.range(of: term, options: [.caseInsensitive, .diacriticInsensitive]) != nil } }
    }
    static func matchesStatus(_ status: String, selected: String) -> Bool {
        if selected.isEmpty { return true }
        if selected == "cancelled" { return ["cancelled", "canceled"].contains(status) }
        return status == selected
    }
    static func appendUnique<Item: Identifiable>(_ existing: [Item], _ incoming: [Item]) -> [Item] {
        var seen = Set(existing.map(\.id))
        return existing + incoming.filter { seen.insert($0.id).inserted }
    }
    /// A later page can contain an updated copy of a previously loaded ID.
    /// Keep its position but replace stale fields; append genuinely new records.
    static func mergeLatest<Item: Identifiable>(_ existing: [Item], _ incoming: [Item]) -> [Item] {
        var result: [Item] = []
        var positions: [Item.ID: Int] = [:]
        for item in existing + incoming {
            if let index = positions[item.id] { result[index] = item }
            else { positions[item.id] = result.count; result.append(item) }
        }
        return result
    }

}

/// HF24 library cursor is the exclusive lower bound on a lowercase 32-hex
/// record ID. Requesting the immediate predecessor positions one page at the
/// exact target without traversing the entire library or guessing a filename.
enum ServerLibraryLookup {
    static func predecessor(of id: String) -> String? {
        let digits = Array("0123456789abcdef")
        var characters = Array(id)
        guard characters.count == 32, characters.allSatisfy({ digits.contains($0) }) else { return nil }
        for i in characters.indices.reversed() {
            guard let n = digits.firstIndex(of: characters[i]) else { return nil }
            if n > 0 { characters[i] = digits[n-1]; return String(characters) }
            characters[i] = "f"
        }
        return nil // minimum ID: use the first page without a cursor
    }
    static func exact<Item: Identifiable>(_ id: String, in items: [Item]) -> Item? where Item.ID == String {
        let matches = items.filter { $0.id == id }
        return matches.count == 1 ? matches.first : nil
    }
}

/// Read-only workbench filter. Selecting a category never starts a task.
enum LocalTaskCategory: String, CaseIterable, Identifiable {
    case all, signing, publication, installation, renewal
    var id: String { rawValue }
    var title: String {
        switch self {
        case .all: return "全部"
        case .signing: return "签名"
        case .publication: return "入库"
        case .installation: return "安装"
        case .renewal: return "续期"
        }
    }
    func includes(_ value: Self) -> Bool { self == .all || self == value }
}

/// Only the server's freshly read state can enable original signing or archive actions.
enum ServerOriginalActions {
    static func canSign(state: String?) -> Bool { state == "AVAILABLE" }
    static func archiveAction(state: String?) -> Bool? {
        switch state { case "AVAILABLE": return true; case "ARCHIVED": return false; default: return nil }
    }
}

/// A version-library transfer belongs to one artifact kind, exact record and
/// server session, not to the app title or displayed version number.
struct ServerVersionArtifactKey: Hashable {
    let kind: String
    let recordID: String
    let epoch: UUID
}

/// A display-only time window. Apply after exact identity and latest-result
/// projection, so filtering dates cannot turn an old failure into a new one.
enum HistoryPeriod: String, CaseIterable, Identifiable {
    case all, last7Days, last30Days
    var id: String { rawValue }
    var title: String {
        switch self { case .all: return "全部时间"; case .last7Days: return "近 7 天"; case .last30Days: return "近 30 天" }
    }
    func includes(_ date: Date, asOf: Date) -> Bool {
        switch self {
        case .all: return true
        case .last7Days, .last30Days:
            let days = self == .last7Days ? 7.0 : 30.0
            return date <= asOf && date >= asOf.addingTimeInterval(-days * 86400)
        }
    }
}
