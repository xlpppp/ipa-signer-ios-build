import Foundation

/// Common display vocabulary only. Each workflow keeps its authoritative
/// journal; a historical receipt never proves current installation or access.
struct LocalReceiptProjection: Identifiable, Equatable {
    enum Stage: String, CaseIterable { case signing, publication, installation, renewal }
    enum Status: String, CaseIterable { case recorded, attention, unknown, failed }
    let stage: Stage
    let recordID: UUID
    let operationID: UUID?
    let date: Date
    let title: String
    let detail: String
    let status: Status
    // Equality also pins non-visible evidence when reopening a selected row.
    var renewalAttempt: LocalRenewalAttempt? = nil
    var id: String { stage.rawValue + ":" + recordID.uuidString + ":" + (operationID?.uuidString ?? "") }
    static func publications(history: [LocalSignRecord], pending: [LocalSignRecord]) -> [Self]? {
        guard Set(history.map(\.id)).count == history.count, Set(pending.map(\.id)).count == pending.count,
              pending.allSatisfy(ManualPublicationStore.valid),
              pending.allSatisfy({ p in history.filter { $0.id == p.id }.allSatisfy { $0 == p } }) else { return nil }
        let pendingIDs = Set(pending.map(\.id))
        let signed = history.filter { !pendingIDs.contains($0.id) }.map { r in
            Self(stage: .signing, recordID: r.id, operationID: nil, date: r.created, title: r.sourceName,
                detail: ManualPublicationStore.valid(r) ? "签名产物历史已记录 · 不代表安装" : "历史身份或摘要不完整 · 待核对",
                status: ManualPublicationStore.valid(r) ? .recorded : .unknown)
        }
        return signed + pending.map { r in
            Self(stage: .publication, recordID: r.id, operationID: nil, date: r.created, title: r.sourceName, detail: "待恢复入库 · 不重新签名", status: .attention)
        }
    }
    static func installations(_ records: [LocalInstallRecord]) -> [Self]? {
        guard Set(records.map(\.id)).count == records.count else { return nil }
        return records.map { r in
            let status: Status, detail: String
            switch r.state {
            case .observed: status = .recorded; detail = "历史安装已确认 · 非实时设备状态"
            case .transferFailed: status = .failed; detail = "传输失败 · 未提交安装"
            case .reviewed: status = .unknown; detail = "人工处理过 · 不代表安装成功"
            default: status = .unknown; detail = "安装结果待核对 · 不自动重试"
            }
            return Self(stage: .installation, recordID: r.id, operationID: nil, date: r.created, title: r.artifactName, detail: detail, status: status)
        }
    }
    static func renewals(_ plans: [LocalRenewalPlan]) -> [Self]? {
        let attempts = plans.flatMap(\.attempts)
        guard Set(plans.map(\.id)).count == plans.count, Set(attempts.map(\.id)).count == attempts.count else { return nil }
        return plans.flatMap { plan in
            plan.attempts.map { a in
                let status: Status
                if plan.pendingOperation == a.id { status = .unknown }
                else { switch a.state {
                case .installed: status = .recorded
                case .pending, .needsReview: status = .unknown
                case .deferred, .authenticationRequired, .sourceUpdateRequired: status = .attention
                } }
                let detail = status == .unknown ? "原续期操作待核对 · 不自动重试" : a.state.displayTitle + " · 历史操作"
                return Self(stage: .renewal, recordID: plan.id, operationID: a.id, date: a.startedAt,
                    title: plan.bundleIDs.first ?? "续期计划", detail: detail, status: status, renewalAttempt: a)
            }
        }
    }
    /// Exact publication index for a single read. Keep both ID and output-name
    /// uniqueness checks, including identical pending/history copies.
    struct PublicationIndex {
        private let historyByID: [UUID: [LocalSignRecord]]
        private let pendingByID: [UUID: [LocalSignRecord]]
        private let historyByName: [String: [LocalSignRecord]]
        private let pendingByName: [String: [LocalSignRecord]]
        init?(history: [LocalSignRecord], pending: [LocalSignRecord]) {
            guard LocalReceiptProjection.publications(history: history, pending: pending) != nil else { return nil }
            historyByID = Dictionary(grouping: history, by: \.id)
            pendingByID = Dictionary(grouping: pending, by: \.id)
            historyByName = Dictionary(grouping: history, by: \.outputName)
            pendingByName = Dictionary(grouping: pending, by: \.outputName)
        }
        func exact(_ id: UUID) -> LocalSignRecord? {
            guard let record = historyByID[id]?.first ?? pendingByID[id]?.first,
                  ManualPublicationStore.valid(record) else { return nil }
            for group in [historyByID[id], pendingByID[id], historyByName[record.outputName], pendingByName[record.outputName]] {
                if let group, group != [record] { return nil }
            }
            return record
        }
    }
    /// A user-selected signing receipt is the scope, not a mutable file or a
    /// matching application name. Revalidate both publication stores on reload.
    static func exactPublication(_ approved: LocalSignRecord, history: [LocalSignRecord], pending: [LocalSignRecord]) -> Bool {
        guard ManualPublicationStore.valid(approved), publications(history: history, pending: pending) != nil else { return false }
        let h = history.filter { $0.id == approved.id || $0.outputName == approved.outputName }
        let p = pending.filter { $0.id == approved.id || $0.outputName == approved.outputName }
        return (!h.isEmpty || !p.isEmpty) && (h.isEmpty || h == [approved]) && (p.isEmpty || p == [approved])
    }
    /// Candidate metadata for a user-requested file lookup. This does not
    /// prove bytes: the caller must verify the digest and filesystem snapshot.
    struct ArtifactLocator: Equatable, Sendable {
        let url: URL
        let digest: String
    }
    static func artifactLocator(_ approved: LocalSignRecord, history: [LocalSignRecord], pending: [LocalSignRecord],
                                directory: URL, candidates: [(URL, String)]) -> ArtifactLocator? {
        guard exactPublication(approved, history: history, pending: pending),
              let digest = approved.publishedInstallDigest(history: history, pending: pending) else { return nil }
        let matches = candidates.filter { $0.0.lastPathComponent == approved.outputName }
        guard matches.count == 1, let (url, classification) = matches.first,
              url.deletingLastPathComponent() == directory, url.pathExtension.lowercased() == "ipa",
              classification == "local-experimental-signed" else { return nil }
        return .init(url: url, digest: digest)
    }
    /// Historical install linkage requires the exact signed bytes and complete
    /// component/personal identity. Never infer an operation from time or name.
    static func linkedInstallations(_ approved: LocalSignRecord, records: [LocalInstallRecord]) -> [LocalInstallRecord]? {
        guard ManualPublicationStore.valid(approved), installations(records) != nil else { return nil }
        return records.filter { r in
            r.artifactName == approved.outputName && r.artifactSHA256 == approved.outputSHA256 &&
            r.bundleIDs == approved.bundleIDs && r.personalRecordID == approved.personalRecordID
        }
    }
    /// A publication for a renewal may be the initially selected artifact, a
    /// fresh signature, or a retained pre-submit output from an earlier attempt.
    /// A coincident operation ID alone never authorizes another publication.
    private static func matchesSource(_ item: LocalSignRecord, install: LocalInstallRecord,
                                      plan: LocalRenewalPlan, attempt: LocalRenewalAttempt) -> Bool {
        guard let binding = plan.personal, install.id == attempt.id, install.personalRecordID == item.id,
              item.personalRecordID == item.id, item.bundleIDs == plan.bundleIDs,
              item.profileExpiry.map({ $0 == install.profileExpiry }) ?? true else { return false }
        if let source = attempt.source {
            guard source.sourceName == item.sourceName, source.sourceSHA256 == item.sourceSHA256,
                  source.bundleIDs == item.bundleIDs else { return false }
        } else {
            let original = plan.sourceName == item.sourceName && plan.sourceSHA256 == item.sourceSHA256
            guard original || (plan.sourceRevisions ?? []).contains(where: {
                $0.sourceName == item.sourceName && $0.sourceSHA256 == item.sourceSHA256 &&
                $0.binding.teamID == install.team && $0.binding.deviceID == install.device
            }) else { return false }
        }
        if let pin = attempt.installedArtifact {
            guard pin.operationID == install.id, pin.artifactID == item.id, pin.digest == install.artifactSHA256,
                  pin.installedAt == install.acknowledgedAt, pin.expiry == install.profileExpiry else { return false }
        }
        let bindings = ([binding] + (plan.sourceRevisions ?? []).map(\.binding)).filter { $0.initialArtifactID == item.id }
        if !bindings.isEmpty {
            return bindings.allSatisfy { $0.initialArtifactSHA256 == nil || $0.initialArtifactSHA256 == item.outputSHA256 }
        }
        return plan.recognizesArtifact(item.id, for: attempt)
    }

    /// Execution needs a completed publication and an observed device journal
    /// entry. This is stricter than the read-only history projection below.
    static func renewalInstallation(plan: LocalRenewalPlan, operation: UUID?, installs: [LocalInstallRecord],
                                    history: [LocalSignRecord], pending: [LocalSignRecord]) throws -> LocalRenewalInstallation? {
        guard let binding = plan.personal, let index = PublicationIndex(history: history, pending: pending),
              !plan.bundleIDs.isEmpty, Set(plan.bundleIDs).count == plan.bundleIDs.count,
              Set(installs.map(\.id)).count == installs.count else { throw LocalRenewalError.invalidReceipt }
        guard let operation else {
            guard let initial = index.exact(binding.initialArtifactID), initial.personalRecordID == initial.id,
                  initial.sourceName == plan.sourceName, initial.sourceSHA256 == plan.sourceSHA256,
                  initial.bundleIDs == plan.bundleIDs,
                  plan.acceptsArtifact(id: initial.id, digest: initial.publishedInstallDigest(history: history, pending: pending))
            else { throw LocalRenewalError.invalidReceipt }
            return nil
        }
        guard let record = LocalInstallRecord.exactHistoryRecord(operationID: operation, records: installs),
              record.state == .observed, let at = record.acknowledgedAt, let id = record.personalRecordID,
              record.device == binding.deviceID, record.team == binding.teamID, record.bundleIDs == plan.bundleIDs,
              let item = index.exact(id), item.personalRecordID == id, item.outputName == record.artifactName,
              item.sourceName == plan.sourceName, item.sourceSHA256 == plan.sourceSHA256,
              item.bundleIDs == record.bundleIDs, item.profileExpiry == record.profileExpiry,
              item.publishedInstallDigest(history: history, pending: pending) == record.artifactSHA256,
              plan.acceptsArtifact(id: id, digest: record.artifactSHA256) else { throw LocalRenewalError.invalidReceipt }
        if let attempt = plan.attempts.first(where: { $0.id == operation }) {
            guard matchesSource(item, install: record, plan: plan, attempt: attempt) else { throw LocalRenewalError.invalidReceipt }
        } else if id != binding.initialArtifactID { throw LocalRenewalError.invalidReceipt }
        return .init(operationID: operation, artifactID: id, digest: record.artifactSHA256, installedAt: at, expiry: record.profileExpiry)
    }
    #if os(iOS)
    @MainActor static func readRenewalInstallation(_ plan: LocalRenewalPlan, _ operation: UUID?) throws -> LocalRenewalInstallation? {
        let vault = DocumentVault()
        return try renewalInstallation(plan: plan, operation: operation, installs: LocalDeviceInstaller.shared.recordedInstalls(),
                                       history: vault.signHistory().load(), pending: vault.manualPublications().pending())
    }
    #endif

    /// Navigate to the installation the selected attempt was renewing, even
    /// when that attempt never reached its own device submission.
    static func renewalSource(for selected: Self, history: [LocalSignRecord], pending: [LocalSignRecord],
                              installs: [LocalInstallRecord], plans: [LocalRenewalPlan]) -> InstallationChainEntry? {
        guard selected.stage == .renewal, let attempt = selected.renewalAttempt,
              let source = attempt.source, let pin = attempt.sourceInstallation,
              renewals(plans)?.filter({ $0.id == selected.id }) == [selected],
              let plan = plans.first(where: { $0.id == selected.recordID }), source.id == plan.id,
              source.accountAlias == plan.accountAlias, source.bundleIDs == plan.bundleIDs,
              let previous = plan.attempts.prefix(while: { $0.id != attempt.id }).last(where: { $0.state == .installed }),
              previous.id == pin.operationID, previous.installedArtifact.map({ $0 == pin }) ?? true,
              let record = LocalInstallRecord.exactHistoryRecord(operationID: pin.operationID, records: installs),
              record.state == .observed, record.acknowledgedAt == pin.installedAt, record.profileExpiry == pin.expiry,
              record.device == source.deviceID, record.team == source.teamID, record.bundleIDs == source.bundleIDs,
              record.personalRecordID == pin.artifactID, record.artifactSHA256 == pin.digest,
              let entry = installationChainEntry(record, history: history, pending: pending, installs: installs),
              entry.publication.sourceName == source.sourceName, entry.publication.sourceSHA256 == source.sourceSHA256,
              entry.publication.publishedInstallDigest(history: history, pending: pending) == pin.digest,
              linkedRenewals(entry.publication, installs: installs, plans: plans)?.contains(where: {
                  $0.recordID == plan.id && $0.operationID == previous.id && $0.status == .recorded
              }) == true else { return nil }
        return entry
    }
    static func exactRenewalPlan(for record: LocalInstallRecord, publication: LocalSignRecord,
                                 plans: [LocalRenewalPlan]) -> LocalRenewalPlan? {
        guard publication.outputName == record.artifactName, publication.outputSHA256 == record.artifactSHA256,
              let plan = LocalRenewalPlan.installationPlan(operationID: record.id, device: record.device, team: record.team,
                  bundleIDs: record.bundleIDs, personalRecordID: record.personalRecordID, plans: plans),
              let attempt = plan.attempts.first(where: { $0.id == record.id }),
              matchesSource(publication, install: record, plan: plan, attempt: attempt) else { return nil }
        return plan
    }
    /// A renewal attempt belongs to the selected signing receipt only when its
    /// operation ID is also in the exact matching install journal. A current
    /// plan binding or a shared Bundle ID alone cannot identify past attempts.
    static func linkedRenewals(_ approved: LocalSignRecord, installs: [LocalInstallRecord], plans: [LocalRenewalPlan]) -> [Self]? {
        guard let matching = linkedInstallations(approved, records: installs), let rows = renewals(plans) else { return nil }
        var linked: [String: LocalInstallRecord] = [:]
        for r in matching where r.personalRecordID == approved.id {
            if let plan = exactRenewalPlan(for: r, publication: approved, plans: plans) {
                linked[plan.id.uuidString + ":" + r.id.uuidString] = r
            }
        }
        return rows.compactMap { row in
            guard let op = row.operationID, let install = linked[row.recordID.uuidString + ":" + op.uuidString] else { return nil }
            if row.status == .recorded && install.state != .observed {
                return Self(stage: row.stage, recordID: row.recordID, operationID: op, date: row.date, title: row.title,
                            detail: "续期与安装历史状态不一致 · 待核对原操作", status: .unknown, renewalAttempt: row.renewalAttempt)
            }
            return row
        }
    }
    /// Reverse navigation re-reads the original operation and both publication
    /// stores; a stale snapshot, ambiguous identity or missing journal never
    /// falls back to the current plan, filename alone or unscoped history.
    enum Origin: Equatable {
        case installation(LocalInstallRecord)
        case renewal(planID: UUID, attempt: LocalRenewalAttempt)
        /// Find the exact projected origin only after the publication scope has
        /// been revalidated. No match or duplicate means no focus, not fallback.
        func focusedReceipt(in rows: [LocalReceiptProjection]) -> LocalReceiptProjection? {
            let matches = rows.filter { row in
                switch self {
                case .installation(let record):
                    return row.stage == .installation && row.recordID == record.id && row.operationID == nil
                case .renewal(let planID, let attempt):
                    return row.stage == .renewal && row.recordID == planID && row.operationID == attempt.id
                }
            }
            return matches.count == 1 ? matches.first : nil
        }
    }
    static func publication(for origin: Origin, history: [LocalSignRecord], pending: [LocalSignRecord],
                            installs: [LocalInstallRecord], plans: [LocalRenewalPlan]) -> LocalSignRecord? {
        guard installations(installs) != nil, publications(history: history, pending: pending) != nil else { return nil }
        let receipt: LocalInstallRecord
        switch origin {
        case .installation(let approved):
            guard let current = LocalInstallRecord.exactHistoryRecord(operationID: approved.id, records: installs), current == approved else { return nil }
            receipt = current
        case .renewal(let planID, let attempt):
            guard renewals(plans) != nil, let plan = plans.first(where: { $0.id == planID }),
                  plan.attempts.filter({ $0.id == attempt.id }) == [attempt],
                  let current = LocalInstallRecord.exactHistoryRecord(operationID: attempt.id, records: installs),
                  let matchingPlan = LocalRenewalPlan.installationPlan(operationID: current.id, device: current.device, team: current.team,
                      bundleIDs: current.bundleIDs, personalRecordID: current.personalRecordID, plans: plans),
                  matchingPlan.id == planID else { return nil }
            receipt = current
        }
        let matching = (history + pending).filter { $0.outputName == receipt.artifactName }
        guard let item = matching.first, matching.allSatisfy({ $0 == item }),
              exactPublication(item, history: history, pending: pending),
              linkedInstallations(item, records: installs)?.contains(receipt) == true else { return nil }
        if case .renewal(let planID, let attempt) = origin {
            guard linkedRenewals(item, installs: installs, plans: plans)?.contains(where: { $0.recordID == planID && $0.operationID == attempt.id }) == true else { return nil }
        }
        return item
    }
    /// An explicit global-history selection must still match fresh authoritative
    /// records before it can open a narrower operation chain. No inferred link.
    enum ChainTarget: Equatable {
        case publication(LocalSignRecord)
        case origin(Origin)
    }
    static func chainTarget(for selected: Self, history: [LocalSignRecord], pending: [LocalSignRecord],
                            installs: [LocalInstallRecord]?, plans: [LocalRenewalPlan]?) -> ChainTarget? {
        switch selected.stage {
        case .signing, .publication:
            guard publications(history: history, pending: pending)?.filter({ $0.id == selected.id }) == [selected],
                  let record = (history + pending).first(where: { $0.id == selected.recordID }),
                  exactPublication(record, history: history, pending: pending) else { return nil }
            return .publication(record)
        case .installation:
            guard let installs, installations(installs)?.filter({ $0.id == selected.id }) == [selected],
                  let record = LocalInstallRecord.exactHistoryRecord(operationID: selected.recordID, records: installs) else { return nil }
            let origin = Origin.installation(record)
            guard publication(for: origin, history: history, pending: pending, installs: installs, plans: []) != nil else { return nil }
            return .origin(origin)
        case .renewal:
            guard let installs, let plans, renewals(plans)?.filter({ $0.id == selected.id }) == [selected],
                  let plan = plans.first(where: { $0.id == selected.recordID }),
                  let attempt = plan.attempts.first(where: { $0.id == selected.operationID }) else { return nil }
            let origin = Origin.renewal(planID: plan.id, attempt: attempt)
            guard publication(for: origin, history: history, pending: pending, installs: installs, plans: plans) != nil else { return nil }
            return .origin(origin)
        }
    }
    /// From a scoped chain, retain the original attempt, not just the plan ID.
    /// The selected projection must still match the fresh linked projection,
    /// including a renewal whose installation evidence contradicts its status.
    static func exactLinkedOrigin(for selected: Self, publication: LocalSignRecord,
                                  history: [LocalSignRecord], pending: [LocalSignRecord],
                                  installs: [LocalInstallRecord], plans: [LocalRenewalPlan]?) -> Origin? {
        guard exactPublication(publication, history: history, pending: pending) else { return nil }
        let candidate: Origin
        switch selected.stage {
        case .installation:
            guard let linked = linkedInstallations(publication, records: installs),
                  installations(linked)?.filter({ $0.id == selected.id }) == [selected],
                  let record = LocalInstallRecord.exactHistoryRecord(operationID: selected.recordID, records: linked) else { return nil }
            candidate = .installation(record)
        case .renewal:
            guard let plans, linkedRenewals(publication, installs: installs, plans: plans)?.filter({ $0.id == selected.id }) == [selected],
                  let plan = plans.first(where: { $0.id == selected.recordID }),
                  let attempt = plan.attempts.first(where: { $0.id == selected.operationID }) else { return nil }
            candidate = .renewal(planID: plan.id, attempt: attempt)
        default: return nil
        }
        return Self.publication(for: candidate, history: history, pending: pending, installs: installs, plans: plans ?? []) == publication ? candidate : nil
    }
    /// A summary of the loaded history, never a live task or device status.
    /// The latest record is determined within each stage; tied dates remain
    /// ambiguous and missing/unreadable stages cannot imply completion.
    struct StageSummary: Identifiable, Equatable {
        let stage: Stage
        let count: Int
        let exceptionCount: Int
        let latestAt: Date?
        let latestStatus: Status?
        let latestIDs: Set<String>
        var ambiguous: Bool { latestIDs.count > 1 }
        /// Only latest candidates with a non-recorded result or a time tie.
        /// Missing stages are not fabricated as failed receipts.
        var latestReviewIDs: Set<String> {
            if ambiguous { return latestIDs }
            guard let latestStatus, latestStatus != .recorded else { return [] }
            return latestIDs
        }
        var id: Stage { stage }
    }
    static func stageSummaries(_ rows: [Self]) -> [StageSummary] {
        Stage.allCases.map { stage in
            let records = rows.filter { $0.stage == stage }
            let latest = records.map(\.date).max()
            let candidates = records.filter { $0.date == latest }
            return StageSummary(stage: stage, count: records.count,
                                exceptionCount: records.filter { $0.status != .recorded }.count,
                                latestAt: latest, latestStatus: candidates.count == 1 ? candidates.first?.status : nil,
                                latestIDs: Set(candidates.map(\.id)))
        }
    }
    /// A chronological classification is only meaningful within one exact
    /// publication. Global history remains a collection of independent receipts.
    enum HistoryDisposition: String, CaseIterable, Identifiable {
        case recorded, review, earlier
        var id: String { rawValue }
        var label: String {
            switch self {
            case .recorded: return "已记录回执"
            case .review: return "待核对 / 需处理"
            case .earlier: return "较早阶段回执"
            }
        }
    }
    static func historyDispositions(_ rows: [Self], unreadable: Set<Stage>, exactScope: Bool) -> [String: HistoryDisposition]? {
        guard Set(rows.map(\.id)).count == rows.count else { return nil }
        let summaries = stageSummaries(rows)
        let latest = Set(summaries.flatMap(\.latestIDs))
        let review = Set(summaries.flatMap(\.latestReviewIDs))
        var result: [String: HistoryDisposition] = [:]
        for row in rows where !unreadable.contains(row.stage) {
            if exactScope && !latest.contains(row.id) { result[row.id] = .earlier }
            else if (exactScope && review.contains(row.id)) || row.status != .recorded { result[row.id] = .review }
            else { result[row.id] = .recorded }
        }
        return result
    }
    /// Verify the exact selected projection again after resolving its origin.
    /// The origin alone does not freeze a renewal's related installation state.
    static func matchesExpectedOrigin(_ selected: Self?, origin: Origin?, rows: [Self]) -> Bool {
        guard let selected else { return true }
        return origin?.focusedReceipt(in: rows) == selected
    }
    /// Loaded scope coverage, separate from the display filters and latest result.
    struct Coverage: Equatable {
        let loadedCount: Int
        let visibleCount: Int
        let missingStages: [Stage]
        let unreadableStages: [Stage]
        let ambiguousStages: [Stage]
        var hiddenCount: Int { loadedCount - visibleCount }
    }
    static func coverage(_ rows: [Self], visible: [Self], unreadable: Set<Stage>, exactScope: Bool) -> Coverage {
        let ids = Set(rows.map(\.id))
        let summaries = stageSummaries(rows)
        return Coverage(loadedCount: ids.count,
                        visibleCount: Set(visible.map(\.id)).intersection(ids).count,
                        missingStages: exactScope ? summaries.filter { $0.count == 0 && !unreadable.contains($0.stage) }.map(\.stage) : [],
                        unreadableStages: Stage.allCases.filter { unreadable.contains($0) },
                        ambiguousStages: exactScope ? summaries.filter { $0.ambiguous && !unreadable.contains($0.stage) }.map(\.stage) : [])
    }
    /// Global workbench coverage is a count of historical operation receipts,
    /// not a count of apps or a latest device state. A missing source is nil,
    /// distinct from a successfully read empty source. Signing and publication
    /// share the same identity projection and must be read together.
    struct WorkbenchStageCoverage: Identifiable, Equatable {
        let stage: Stage
        let total: Int?
        let recorded: Int?
        let attention: Int?
        let unknown: Int?
        let failed: Int?
        var id: Stage { stage }
        var reviewCount: Int? {
            guard let attention, let unknown, let failed else { return nil }
            return attention + unknown + failed
        }
    }
    static func workbenchCoverage(history: [LocalSignRecord]?, pending: [LocalSignRecord]?,
                                  installs: [LocalInstallRecord]?, plans: [LocalRenewalPlan]?) -> [WorkbenchStageCoverage] {
        let publicationRows: [Self]?
        if let history, let pending { publicationRows = publications(history: history, pending: pending) }
        else { publicationRows = nil }
        let installRows = installs.flatMap { installations($0) }
        let renewalRows = plans.flatMap { renewals($0) }
        return Stage.allCases.map { stage in
            let source: [Self]?
            switch stage {
            case .signing, .publication: source = publicationRows
            case .installation: source = installRows
            case .renewal: source = renewalRows
            }
            let rows = source?.filter { $0.stage == stage }
            return WorkbenchStageCoverage(stage: stage, total: rows?.count,
                recorded: rows?.filter { $0.status == .recorded }.count,
                attention: rows?.filter { $0.status == .attention }.count,
                unknown: rows?.filter { $0.status == .unknown }.count,
                failed: rows?.filter { $0.status == .failed }.count)
        }
    }
    /// A version row can display receipt metadata only for an unambiguous
    /// publication. The actual file hash is checked in the existing detail flow.
    struct VersionChainSummary: Equatable {
        let publication: LocalSignRecord
        let stages: [StageSummary]
        let unreadable: Set<Stage>
        var latestReviewCount: Int { stages.filter { !unreadable.contains($0.stage) }.reduce(0) { $0 + $1.latestReviewIDs.count } }
        var state: VersionChainFilter {
            if latestReviewCount > 0 { return .review }
            return unreadable.isEmpty ? .recorded : .unknown
        }
        var statusDetail: String {
            state.label + " · 最新待核对 \(latestReviewCount) 条" + (unreadable.isEmpty ? "" : " · \(unreadable.count) 阶段不可读")
        }
        /// Exact snapshot equality is required for pending workbench entries.
        static func lookup(publication: LocalSignRecord, index: [String: Self]?) -> Self? {
            guard let value = index?[publication.outputName], value.publication == publication else { return nil }
            return value
        }
        func stage(_ stage: Stage) -> StageSummary? {
            guard !unreadable.contains(stage) else { return nil }
            return stages.first { $0.stage == stage }
        }
        static func lookup(outputName: String, mainID: String?, classification: String, index: [String: Self]?) -> Self? {
            guard classification == "local-experimental-signed", let mainID,
                  let value = index?[outputName], value.publication.bundleIDs.first == mainID else { return nil }
            return value
        }
    }
    enum VersionChainFilter: String, CaseIterable, Identifiable {
        case all, review, recorded, unresolved, unknown, notApplicable
        var id: String { rawValue }
        var label: String {
            switch self {
            case .all: return "全部回执状态"
            case .review: return "有待核对回执"
            case .recorded: return "已记录 · 无待核对"
            case .unresolved: return "无唯一关联回执"
            case .unknown: return "回执未知或部分不可读"
            case .notApplicable: return "非本机签名操作链"
            }
        }
        static func state(outputName: String, mainID: String?, classification: String, unchanged: Bool,
                          index: [String: VersionChainSummary]?) -> Self {
            guard classification == "local-experimental-signed" else { return .notApplicable }
            guard unchanged, mainID != nil, let index else { return .unknown }
            guard let summary = VersionChainSummary.lookup(outputName: outputName, mainID: mainID,
                classification: classification, index: index) else { return .unresolved }
            return summary.state
        }
        static func state(publication: LocalSignRecord, index: [String: VersionChainSummary]?) -> Self {
            guard let index else { return .unknown }
            return VersionChainSummary.lookup(publication: publication, index: index)?.state ?? .unresolved
        }
        func matches(_ state: Self) -> Bool { self == .all || self == state }
    }
    static func versionChainIndex(history: [LocalSignRecord]?, pending: [LocalSignRecord]?,
                                  installs: [LocalInstallRecord]?, plans: [LocalRenewalPlan]?,
                                  outputNames: Set<String>? = nil) -> [String: VersionChainSummary]? {
        guard let history, let pending, let publications = publications(history: history, pending: pending),
              let identityIndex = PublicationIndex(history: history, pending: pending) else { return nil }
        let candidates = Dictionary(grouping: history + pending, by: \.outputName)
        let publicationRows = Dictionary(grouping: publications, by: \.recordID)
        let installationRows = installs.flatMap { installations($0) }
        var result: [String: VersionChainSummary] = [:]
        for (name, snapshots) in candidates where outputNames?.contains(name) ?? true {
            guard let record = snapshots.first, snapshots.allSatisfy({ $0 == record }),
                  identityIndex.exact(record.id) == record else { continue }
            var rows = publicationRows[record.id] ?? []
            var unreadable = Set<Stage>()
            if let installs, let installationRows, let linked = linkedInstallations(record, records: installs) {
                let ids = Set(linked.map(\.id))
                rows += installationRows.filter { ids.contains($0.recordID) }
                if let plans, let linked = linkedRenewals(record, installs: installs, plans: plans) { rows += linked }
                else { unreadable.insert(.renewal) }
            } else { unreadable.formUnion([.installation, .renewal]) }
            result[name] = VersionChainSummary(publication: record, stages: stageSummaries(rows), unreadable: unreadable)
        }
        return result
    }
    struct InstallationChainEntry: Equatable {
        let publication: LocalSignRecord
        let origin: Origin
        let receipt: LocalReceiptProjection
    }
    static func installationChainEntry(_ record: LocalInstallRecord, history: [LocalSignRecord]?,
                                       pending: [LocalSignRecord]?, installs: [LocalInstallRecord]?) -> InstallationChainEntry? {
        guard let history, let pending, let installs, let projections = installations(installs) else { return nil }
        let origin = Origin.installation(record)
        guard let publication = publication(for: origin, history: history, pending: pending, installs: installs, plans: []),
              let receipt = origin.focusedReceipt(in: projections) else { return nil }
        return .init(publication: publication, origin: origin, receipt: receipt)
    }
    static func ordered(_ rows: [Self]) -> [Self] {
        rows.sorted { $0.date == $1.date ? $0.id < $1.id : $0.date > $1.date }
    }
}
