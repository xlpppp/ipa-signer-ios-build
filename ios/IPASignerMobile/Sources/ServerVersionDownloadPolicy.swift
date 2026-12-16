import Foundation

/// Project only loaded, uniquely identified versions into the existing transfer
/// workbench. Missing availability is not a positive signed-artifact receipt.
enum ServerVersionDownloadPolicy {
    enum Exclusion: String, Equatable {
        case invalidID, ambiguousID, notSucceeded, unavailable, availabilityUnknown
        var label: String {
            switch self {
            case .invalidID: return "记录 ID 无效"
            case .ambiguousID: return "记录 ID 缺失或不唯一"
            case .notSucceeded: return "签名任务尚未成功"
            case .unavailable: return "服务器报告产物不存在"
            case .availabilityUnknown: return "服务器未确认产物存在"
            }
        }
    }
    static func originalExclusion(id: String, occurrences: Int) -> Exclusion? {
        guard ServerBatchSigningPolicy.validSelection([id]) else { return .invalidID }
        return occurrences == 1 ? nil : .ambiguousID
    }
    static func signedExclusion(_ job: ServerVersionJob, occurrences: Int) -> Exclusion? {
        if let reason = originalExclusion(id: job.id, occurrences: occurrences) { return reason }
        guard job.status == "succeeded" else { return .notSucceeded }
        guard let available = job.artifact_available else { return .availabilityUnknown }
        return available ? nil : .unavailable
    }
    static func eligibleOriginals(_ sources: [ServerVersionSource]) -> [ServerVersionSource] {
        let counts = Dictionary(grouping: sources, by: \.id).mapValues(\.count)
        return sources.filter { originalExclusion(id: $0.id, occurrences: counts[$0.id] ?? 0) == nil }
    }
    static func eligibleSigned(_ jobs: [ServerVersionJob]) -> [ServerVersionJob] {
        let counts = Dictionary(grouping: jobs, by: \.id).mapValues(\.count)
        return jobs.filter { signedExclusion($0, occurrences: counts[$0.id] ?? 0) == nil }
    }
    static func approvedIDs(loaded: [String], selected: Set<String>) -> [String]? {
        let chosen = loaded.filter { selected.contains($0) }
        return chosen.count == selected.count && ServerBatchSigningPolicy.validSelection(chosen) ? chosen : nil
    }
}

