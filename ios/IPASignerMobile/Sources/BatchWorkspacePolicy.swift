import Foundation

/// Only explicit choices across currently reviewed eligible rows; never an authorization grant.
enum BatchWorkspacePolicy {
    static func commonProfiles(_ eligible: [[String]]) -> Set<String> {
        guard let first = eligible.first else { return [] }
        return eligible.dropFirst().reduce(Set(first.filter { !$0.isEmpty })) { $0.intersection($1) }
    }
    /// Fill remaining slots in display order without dropping hidden selections.
    static func addingVisible<ID: Hashable>(_ visible: [ID], to selected: Set<ID>, limit: Int) -> Set<ID> {
        var result = selected
        for id in visible {
            guard result.count < limit else { break }
            result.insert(id)
        }
        return result
    }
    /// Preserve original order and never retry a completed or in-flight row.
    static func downloadIndices(ids: [String], states: [String], retry: Bool, only: Set<String>? = nil) -> [Int] {
        guard ids.count == states.count, Set(ids).count == ids.count else { return [] }
        return ids.indices.filter { index in
            (only?.contains(ids[index]) ?? true) &&
            (retry ? retryableDownload(states[index]) : states[index] == "pending")
        }
    }
    /// Result filtering is display-only. Retry scope is intersected again by downloadIndices.
    static func matchesDownloadFilter(_ state: String, filter: String) -> Bool {
        switch filter {
        case "all": return true
        case "saved": return state == "saved"
        case "unfinished": return retryableDownload(state)
        case "pending": return state == "pending" || state == "downloading"
        default: return false
        }
    }
    static func retryableDownload(_ state: String) -> Bool {
        state == "failed" || state == "notStarted"
    }
}

enum NoticeCategory: String, CaseIterable, Identifiable {
    case all, remote, renewal, operation, other
    var id: String { rawValue }
    var label: String {
        switch self {
        case .all: return "全部"
        case .remote: return "远程通知"
        case .renewal: return "续期到期提醒"
        case .operation: return "本机任务结果"
        case .other: return "本机通知"
        }
    }
    static func classify(id: String, remote: Bool) -> Self {
        if remote { return .remote }
        if id.hasPrefix("local.renewal.") { return .renewal }
        if id.hasPrefix("local.operation.") { return .operation }
        return .other
    }
    func includes(_ category: Self) -> Bool { self == .all || self == category }
}
