import Foundation

/// Reviewed metadata is not an Apple grant. The server repeats preflight on submission.
struct ServerBatchExpectation: Equatable {
    let sourceBundleID: String
    let targetBundleID: String
    let family: String
    let sourceExtensions: [String]

    var isSimpleManual: Bool {
        family == "manual" && !sourceBundleID.isEmpty && sourceBundleID == targetBundleID && sourceExtensions.isEmpty
    }

    func matches(source: String, target: String, family: String, extensions: [String]) -> Bool {
        sourceBundleID == source && targetBundleID == target && self.family == family && sourceExtensions.sorted() == extensions.sorted()
    }
}

enum ServerBatchSigningPolicy {
    static let limit = 10

    // Only an exact identifier or conventional terminal wildcard is admitted
    // to this simplified flow. Other valid configurations remain available
    // in the existing per-IPA advanced signing view.
    static func profileCovers(_ pattern: String, bundleID: String) -> Bool {
        guard bundleID.range(of: "^[A-Za-z0-9_-]+(?:[.][A-Za-z0-9_-]+)+$", options: .regularExpression) != nil else { return false }
        if pattern == bundleID || pattern == "*" { return true }
        guard pattern.hasSuffix(".*") else { return false }
        let prefix = String(pattern.dropLast())
        guard prefix.dropLast().range(of: "^[A-Za-z0-9_-]+(?:[.][A-Za-z0-9_-]+)*$", options: .regularExpression) != nil else { return false }
        return bundleID.hasPrefix(prefix) && bundleID.count > prefix.count
    }

    static func validSelection(_ ids: [String]) -> Bool {
        !ids.isEmpty && ids.count <= limit && Set(ids).count == ids.count &&
        ids.allSatisfy { $0.range(of: "^[0-9a-f]{32}$", options: .regularExpression) != nil }
    }

    // Do not implicitly choose between multiple distinct signing identities.
    static func defaultProfile(_ ids: [String]) -> String {
        ids.count == 1 ? ids[0] : ""
    }
}

enum ServerBatchItemState: String, Equatable {
    case reviewing, ready, blocked, submitting, queued, unknown, notSubmitted

    var label: String {
        switch self {
        case .reviewing: return "正在检查"
        case .ready: return "待提交"
        case .blocked: return "需单独处理"
        case .submitting: return "正在提交"
        case .queued: return "已确认入队"
        case .unknown: return "提交结果待核对"
        case .notSubmitted: return "未提交"
        }
    }
}

/// Single-run ledger. An uncertain result stops the rest of the batch;
/// no in-flight request is replayed, and confirmed rows cannot be resubmitted.
struct ServerBatchRunLedger {
    private(set) var states: [String: ServerBatchItemState]
    private(set) var stopped = false
    private(set) var inFlight: String?

    init(ids: [String]) {
        states = Dictionary(ids.map { ($0, .ready) }, uniquingKeysWith: { first, _ in first })
        if !ServerBatchSigningPolicy.validSelection(ids) { stopped = true }
    }

    mutating func begin(_ id: String) -> Bool {
        guard !stopped, inFlight == nil, states[id] == .ready else { return false }
        states[id] = .submitting
        inFlight = id
        return true
    }

    mutating func finish(_ id: String, confirmed: Bool) -> Bool {
        guard inFlight == id, states[id] == .submitting else { return false }
        inFlight = nil
        states[id] = confirmed ? .queued : .unknown
        if !confirmed { stop() }
        return true
    }

    mutating func stop() {
        stopped = true
        for id in Array(states.keys) where states[id] == .ready { states[id] = .notSubmitted }
    }
}
