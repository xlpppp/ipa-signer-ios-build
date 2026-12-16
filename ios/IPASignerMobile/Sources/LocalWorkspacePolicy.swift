import Foundation

/// UI state only: the persisted installation receipt and renewal engine remain authoritative.
enum LocalRenewalStatus: String, CaseIterable {
    case review, authentication, sourceChanged, unbound, unknownExpiry, expired, due, healthy
    var title: String {
        switch self {
        case .review: return "待核对"
        case .authentication: return "认证暂停"
        case .sourceChanged: return "续期源待更新"
        case .unbound: return "未绑定"
        case .unknownExpiry: return "期限未知"
        case .expired: return "记录已到期"
        case .due: return "进入续期窗口"
        case .healthy: return "未进入续期窗口"
        }
    }
    static func classify(bound: Bool, pending: Bool, authenticationPaused: Bool, sourceChanged: Bool,
                         expiry: Date?, leadHours: Int, now: Date) -> Self {
        if pending { return .review }
        if sourceChanged { return .sourceChanged }
        if authenticationPaused { return .authentication }
        if !bound { return .unbound }
        guard let expiry else { return .unknownExpiry }
        if expiry <= now { return .expired }
        return expiry.timeIntervalSince(now) <= Double(leadHours) * 3600 ? .due : .healthy
    }
    var rank: Int { Self.allCases.firstIndex(of: self) ?? 0 }
}

enum LocalWorkspacePolicy {
    static func exactBinding(appID: String, applicationID: String?, device: String,
                             mainID: String?, team: String?, boundDevice: String?) -> Bool {
        guard let team, !team.isEmpty, let boundDevice, !boundDevice.isEmpty, !device.isEmpty else { return false }
        return mainID == appID && applicationID == team + "." + appID && boundDevice == device
    }
}

/// A deletion confirmation binds to the observed regular file, not just its name.
/// A concurrent writer can still race a filesystem operation; this is not a lock.
struct LocalFileDeletionApproval: Equatable, Sendable {
    let url: URL
    let size: UInt64
    let inode: UInt64
    let volume: UInt64
    let modified: Date
    let created: Date
    static func capture(_ url: URL) -> Self? {
        guard let a = try? FileManager.default.attributesOfItem(atPath: url.path),
              a[.type] as? FileAttributeType == .typeRegular,
              let size = (a[.size] as? NSNumber)?.uint64Value,
              let inode = (a[.systemFileNumber] as? NSNumber)?.uint64Value,
              let volume = (a[.systemNumber] as? NSNumber)?.uint64Value,
              let modified = a[.modificationDate] as? Date,
              let created = a[.creationDate] as? Date else { return nil }
        return .init(url: url, size: size, inode: inode, volume: volume, modified: modified, created: created)
    }
    var unchanged: Bool { Self.capture(url) == self }
    /// Bind an opened detail to its originating file snapshot when available.
    /// Do not silently adopt a replacement at the same path.
    static func openDetail(_ url: URL, expected: Self?) -> Self? {
        guard let current = capture(url), expected.map({ $0 == current }) ?? true else { return nil }
        return current
    }
}

/// A scoped download receipt is a historical reference, not authority to
/// select a different file at the same path or with the same display name.
struct LocalDownloadedFileReference: Identifiable, Equatable {
    let id: String
    let approval: LocalFileDeletionApproval?
    let classification: String

    func currentURL(in scope: [Self], candidates: [(URL, String)]) -> URL? {
        guard let receipt = approval, receipt.unchanged,
              receipt.url.pathExtension.lowercased() == "ipa",
              ["server-original", "server-signed", "server-external-signed"].contains(classification),
              scope.filter({ $0.id == id }) == [self],
              scope.filter({ $0.approval?.url == receipt.url }).count == 1 else { return nil }
        let matches = candidates.filter { $0.0 == receipt.url }
        guard matches.count == 1, matches.first?.1 == classification else { return nil }
        return receipt.url
    }
}

/// Exact snapshot of a user-approved batch; selection changes cannot silently
/// expand the queue or switch its pairing. File identity is rechecked separately.
struct LocalInstallApproval: Equatable {
    let pairing: UUID
    let retry: UUID?
    let files: [LocalFileDeletionApproval]
    var urls: [URL] { files.map(\.url) }
    static func capture(pairing: UUID, retry: UUID?, urls: [URL]) -> Self? {
        guard !urls.isEmpty, Set(urls).count == urls.count, retry == nil || urls.count == 1 else { return nil }
        let snapshots = urls.compactMap(LocalFileDeletionApproval.capture)
        guard snapshots.count == urls.count else { return nil }
        return .init(pairing: pairing, retry: retry, files: snapshots)
    }
    /// Resolve every selected name exactly once. Never silently shorten an approved batch.
    static func captureSelection(pairing: UUID, retry: UUID?, selected: Set<String>, available: [URL]) -> Self? {
        let urls = available.filter { selected.contains($0.lastPathComponent) }
        guard urls.count == selected.count, Set(urls.map(\.lastPathComponent)) == selected else { return nil }
        return capture(pairing: pairing, retry: retry, urls: urls)
    }
    func matches(pairing: UUID?, retry: UUID?, urls: Set<URL>) -> Bool {
        self.pairing == pairing && self.retry == retry && Set(self.urls) == urls && files.allSatisfy(\.unchanged)
    }
}

/// In-memory result presentation for a manual batch. Durable journal state
/// stays authoritative; a different pairing or replaced file never inherits it.
struct LocalInstallBatchOutcome: Equatable {
    let pairing: UUID
    let artifact: LocalFileDeletionApproval
    let operationID: UUID
    func matches(pairing: UUID?, url: URL) -> Bool {
        self.pairing == pairing && artifact.url == url && artifact.unchanged
    }
}

/// Keep the historical canonical name for partial transfers; use an independent
/// content-addressed name for a changed remote revision instead of overwriting.
enum ServerArtifactLocalPolicy {
    static func revisionName(canonical: String, digest: String) -> String? {
        guard canonical.hasSuffix(".ipa"), !canonical.contains("/"), !canonical.contains("\\"),
              !canonical.hasPrefix("."), digest.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil else { return nil }
        return String(canonical.dropLast(4)) + "-" + digest + ".ipa"
    }
}

/// A historical receipt can be linked only by artifact identity, never by
/// filename, timestamp, or Bundle ID alone. This is not a current device scan.
enum LocalHistoryPolicy {
    static func matches(outputName: String, outputDigest: String?, bundleIDs: [String],
                        artifactName: String, artifactDigest: String, receiptIDs: [String]) -> Bool {
        guard let outputDigest, outputDigest.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil,
              !bundleIDs.isEmpty, bundleIDs.allSatisfy({ !$0.isEmpty }), bundleIDs.first == receiptIDs.first,
              Set(bundleIDs).count == bundleIDs.count, Set(receiptIDs).count == receiptIDs.count else { return false }
        return outputName == artifactName && outputDigest == artifactDigest && Set(bundleIDs) == Set(receiptIDs)
    }
}

/// A saved component set may supply an exact subset of its original IDs.
/// Never match by prefix, wildcard, or combine different saved sets.
/// Display metadata only; never changes the saved component-set identity.
struct LocalProfilePresentation: Codable, Equatable, Sendable {
    let name: String
    let favorite: Bool
    static let empty = Self(name: "", favorite: false)
    static func make(name: String, favorite: Bool) -> Self? {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard clean.utf8.count <= 160, !clean.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        return .init(name: clean, favorite: favorite)
    }
    var valid: Bool { Self.make(name: name, favorite: favorite) == self }
    func title(fallback: String) -> String { name.isEmpty ? fallback : name }
}

enum LocalProfileReusePolicy {
    static func permits(requested: [String], saved: [String], exactOnly: Bool) -> Bool {
        let valid: ([String]) -> Bool = { ids in
            !ids.isEmpty && ids.count <= 32 && Set(ids).count == ids.count && ids.allSatisfy {
                $0.utf8.count <= 255 && $0.range(of: "^[A-Za-z0-9_-]+(?:\\.[A-Za-z0-9_-]+)+$", options: .regularExpression) != nil
            }
        }
        guard valid(requested), valid(saved) else { return false }
        return exactOnly ? Set(requested) == Set(saved) : Set(requested).isSubset(of: Set(saved))
    }
}

/// Batch authorization is an intersection, never the union of independent grants.
enum LocalBatchSigningPolicy {
    static let maximumFiles = 12
    static func validSelection(_ urls: [URL]) -> Bool {
        (1...maximumFiles).contains(urls.count) && Set(urls).count == urls.count
    }
    static func commonCertificates(_ grants: [Set<String>]) -> Set<String> {
        guard let first = grants.first else { return [] }
        return grants.dropFirst().reduce(first) { $0.intersection($1) }
    }
    static func ordinaryComponents(_ ids: [String], serverRequired: Bool, targets: [String]) -> Bool {
        guard !serverRequired, ids == targets, !ids.isEmpty,
              !ids.contains("com.deerma.ipasigner.mobile"), !ids.contains("com.deerma.gestaltx"),
              !ids.contains("com.huami.gestultx") else { return false }
        return LocalProfileReusePolicy.permits(requested: ids, saved: ids, exactOnly: true)
    }
}
