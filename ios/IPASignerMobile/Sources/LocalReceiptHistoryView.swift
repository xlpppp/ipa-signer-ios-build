import SwiftUI

@MainActor struct LocalReceiptHistoryView: View {
    @ObservedObject var vault: DocumentVault
    var publication: LocalSignRecord? = nil
    var attentionOnly = false
    var origin: LocalReceiptProjection.Origin? = nil
    var initialReview = false
    var initialStage: LocalReceiptProjection.Stage? = nil
    var expectedOriginReceipt: LocalReceiptProjection? = nil
    var expectedSourceAttempt: LocalReceiptProjection? = nil
    @State private var initialApplied = false
    @State private var period = HistoryPeriod.all
    @State private var periodAnchor = Date()
    @State private var resolvedPublication: LocalSignRecord?
    @State private var scopeUnavailable = false
    @ObservedObject private var renewal = LocalRenewalWorkspace.shared
    @Environment(\.scenePhase) private var phase
    @Environment(\.dynamicTypeSize) private var dynamicType
    @State private var rows: [LocalReceiptProjection] = []
    @State private var unreadable = Set<LocalReceiptProjection.Stage>()
    @State private var query = ""
    @State private var stage = "all"
    @State private var status = "all"
    @State private var reviewOnly = false
    @State private var latestPerStage = false
    @State private var originOnly = false
    @State private var dispositionFilter: LocalReceiptProjection.HistoryDisposition? = nil
    @State private var artifactApproval: LocalFileDeletionApproval?
    @State private var artifactMessage: String?
    @State private var checkingArtifact = false
    @State private var artifactRevision = UUID()
    private struct DetailTarget { let file: VaultFile; let approval: LocalFileDeletionApproval }
    @State private var detailTarget: DetailTarget?
    @State private var showArtifactDetail = false
    @State private var chainTarget: LocalReceiptProjection.ChainTarget?
    @State private var showChain = false
    @State private var chainExpectedPublication: LocalSignRecord?
    @State private var chainExpectedReceipt: LocalReceiptProjection?
    @State private var chainMessage: String?
    @State private var sourceTarget: LocalReceiptProjection.InstallationChainEntry?
    @State private var sourceAttempt: LocalReceiptProjection?
    @State private var showSource = false
    @State private var batchOrigins: [UUID: LocalBatchSigningJournal.ReceiptOrigin] = [:]
    @State private var batchSourceReadable = true
    private var globalScope: Bool { publication == nil && origin == nil }
    private func openRenewalSource(_ row: LocalReceiptProjection) {
        guard globalScope, phase == .active, rows.contains(row) else { return }
        chainMessage = nil; sourceTarget = nil; sourceAttempt = nil
        renewal.reload()
        guard renewal.plansReadable, let history = try? vault.signHistory().load(),
              let pending = try? vault.manualPublications().pending(),
              let installs = try? LocalDeviceInstaller.shared.recordedInstalls(),
              let entry = LocalReceiptProjection.renewalSource(for: row, history: history, pending: pending,
                                                               installs: installs, plans: renewal.plans) else {
            chainMessage = "续期前的安装回执、签名产物或尝试已变化或无法唯一核对。"; return
        }
        sourceTarget = entry; sourceAttempt = row; showSource = true
    }
    private func openChain(_ row: LocalReceiptProjection) {
        guard globalScope, !scopeUnavailable, phase == .active, rows.contains(row) else { return }
        chainMessage = nil; chainTarget = nil; chainExpectedPublication = nil; chainExpectedReceipt = nil
        guard let history = try? vault.signHistory().load(), let pending = try? vault.manualPublications().pending() else {
            chainMessage = "原签名或入库历史不可读取；不会替换其他产物。"; return
        }
        renewal.reload()
        let installs = try? LocalDeviceInstaller.shared.recordedInstalls()
        let plans = renewal.plansReadable ? renewal.plans : nil
        guard let target = LocalReceiptProjection.chainTarget(for: row, history: history, pending: pending,
            installs: installs, plans: plans) else {
            chainMessage = "原回执已变化、缺失或关联不唯一；未进入其他产物。"; return
        }
        if case .origin(let original) = target {
            guard let installs, let exact = LocalReceiptProjection.publication(for: original, history: history, pending: pending,
                installs: installs, plans: plans ?? []) else { chainMessage = "原产物关联已变化或不可读取。"; return }
            let linked: [LocalReceiptProjection]?
            switch original {
            case .installation: linked = LocalReceiptProjection.linkedInstallations(exact, records: installs).flatMap { LocalReceiptProjection.installations($0) }
            case .renewal: linked = plans.flatMap { LocalReceiptProjection.linkedRenewals(exact, installs: installs, plans: $0) }
            }
            guard let linked, let expected = original.focusedReceipt(in: linked) else { chainMessage = "原操作回执关联不唯一。"; return }
            chainExpectedPublication = exact; chainExpectedReceipt = expected
        }
        chainTarget = target; showChain = true
    }
    private func openExactLinkedReceipt(_ row: LocalReceiptProjection) {
        guard origin == nil, let approved = resolvedPublication, !scopeUnavailable, phase == .active, rows.contains(row) else { return }
        chainTarget = nil; chainMessage = nil; chainExpectedPublication = nil; chainExpectedReceipt = nil
        renewal.reload()
        guard let history = try? vault.signHistory().load(), let pending = try? vault.manualPublications().pending(),
              let installs = try? LocalDeviceInstaller.shared.recordedInstalls(),
              let exact = LocalReceiptProjection.exactLinkedOrigin(for: row, publication: approved, history: history, pending: pending,
                installs: installs, plans: renewal.plansReadable ? renewal.plans : nil) else {
            chainMessage = "原安装或续期回执已变化、缺失或关联不唯一；未进入其他操作。"; return
        }
        chainExpectedPublication = approved; chainExpectedReceipt = row
        chainTarget = .origin(exact); showChain = true
    }
    @ViewBuilder private var chainDestination: some View {
        if let target = chainTarget {
            switch target {
            case .publication(let record): AnyView(LocalReceiptHistoryView(vault: vault, publication: record))
            case .origin(let origin): AnyView(LocalReceiptHistoryView(vault: vault, publication: chainExpectedPublication, origin: origin, expectedOriginReceipt: chainExpectedReceipt))
            }
        }
    }

    private func locateArtifact(_ approved: LocalSignRecord) -> LocalReceiptProjection.ArtifactLocator? {
        guard let history = try? vault.signHistory().load(), let pending = try? vault.manualPublications().pending() else { return nil }
        return LocalReceiptProjection.artifactLocator(approved, history: history, pending: pending, directory: vault.directory,
            candidates: vault.files.map { ($0.url, vault.classification($0)) })
    }
    private var verifiedArtifact: VaultFile? {
        guard !scopeUnavailable, let publication = resolvedPublication, let approval = artifactApproval,
              approval.unchanged, approval.url.lastPathComponent == publication.outputName else { return nil }
        let matches = vault.files.filter { $0.url == approval.url }
        guard matches.count == 1, let file = matches.first, vault.classification(file) == "local-experimental-signed" else { return nil }
        return file
    }
    private var originReceipt: LocalReceiptProjection? {
        guard !scopeUnavailable, resolvedPublication != nil else { return nil }
        return origin?.focusedReceipt(in: rows)
    }
    private var summaries: [LocalReceiptProjection.StageSummary] { LocalReceiptProjection.stageSummaries(rows) }
    private var latestIDs: Set<String> { Set(summaries.flatMap(\.latestIDs)) }
    private var tiedLatestIDs: Set<String> { Set(summaries.filter(\.ambiguous).flatMap(\.latestIDs)) }
    private var latestReviewIDs: Set<String> { Set(summaries.flatMap(\.latestReviewIDs)) }
    private var dispositions: [String: LocalReceiptProjection.HistoryDisposition]? {
        guard !scopeUnavailable else { return nil }
        return LocalReceiptProjection.historyDispositions(rows, unreadable: unreadable, exactScope: resolvedPublication != nil)
    }
    private var visible: [LocalReceiptProjection] {
        let latest = latestIDs
        let tied = tiedLatestIDs
        let focusedID = originReceipt?.id
        let classifications = dispositions
        return rows.filter { (dispositionFilter == nil || classifications?[$0.id] == dispositionFilter) && (!originOnly || focusedID == $0.id) && period.includes($0.date, asOf: periodAnchor) && (!attentionOnly || $0.status != .recorded) && (!reviewOnly || $0.status != .recorded || (resolvedPublication != nil && tied.contains($0.id))) &&
            (!latestPerStage || resolvedPublication == nil || latest.contains($0.id)) && (stage == "all" || $0.stage.rawValue == stage) && (status == "all" || $0.status.rawValue == status) &&
            RecordSearch.matches(query, fields: [$0.title, $0.detail, $0.recordID.uuidString, $0.operationID?.uuidString ?? "", stageTitle($0.stage), statusTitle($0.status), resolvedPublication != nil && tied.contains($0.id) ? "时间并列 待核对" : ""]) }
    }
    private var coverage: LocalReceiptProjection.Coverage {
        LocalReceiptProjection.coverage(metricRows, visible: visible, unreadable: unreadable, exactScope: resolvedPublication != nil && !scopeUnavailable && !attentionOnly)
    }
    private func clearFilters() {
        stage = "all"; status = "all"; query = ""; period = .all; reviewOnly = false; latestPerStage = false; originOnly = false; dispositionFilter = nil
    }
    private func showLatestReview() {
        clearFilters(); reviewOnly = true; latestPerStage = resolvedPublication != nil
    }
    private func stageTitle(_ value: LocalReceiptProjection.Stage) -> String {
        switch value { case .signing: return "签名"; case .publication: return "入库"; case .installation: return "安装"; case .renewal: return "续期" }
    }
    private func statusTitle(_ value: LocalReceiptProjection.Status) -> String {
        switch value { case .recorded: return "历史已记录"; case .attention: return "需处理"; case .unknown: return "结果待核对"; case .failed: return "失败" }
    }
    private var metricRows: [LocalReceiptProjection] { rows.filter { !attentionOnly || $0.status != .recorded } }
    private func metricValue(_ count: Int) -> String {
        scopeUnavailable || unreadable.count == LocalReceiptProjection.Stage.allCases.count ? "—" : String(count)
    }
    @ViewBuilder private var metrics: some View {
        SignerMetric(title: "历史已记录", value: metricValue(metricRows.filter { $0.status == .recorded }.count))
        SignerMetric(title: "待核对 / 需处理", value: metricValue(metricRows.filter { $0.status == .unknown || $0.status == .attention }.count))
        SignerMetric(title: "失败", value: metricValue(metricRows.filter { $0.status == .failed }.count))
    }
    private func summaryText(_ summary: LocalReceiptProjection.StageSummary) -> String {
        if unreadable.contains(summary.stage) { return "历史不可读取" }
        guard summary.count > 0 else { return "无对应回执 · 状态未知" }
        if summary.ambiguous { return "最新时间并列 · 待核对" }
        return summary.latestStatus.map(statusTitle) ?? "状态未知"
    }
    var body: some View {
        let historyClassifications = dispositions
        List {
            Section {
                VStack(alignment: .leading, spacing: 12) {
                    Label("操作回执", systemImage: "clock.arrow.circlepath").font(.title2.bold())
                    if dynamicType.isAccessibilitySize { VStack(spacing: 8) { metrics } }
                    else { HStack(spacing: 8) { metrics } }
                    Text("按独立历史记录统计，不是应用数，也不表示当前设备仍已安装。待签名与计划待办见任务工作台。") .font(.caption).foregroundStyle(.secondary)
                    if let publication = resolvedPublication {
                        Text(publication.outputName).font(.caption.monospaced()).textSelection(.enabled)
                        Text("仅关联原签名回执、相同产物摘要及精确安装操作；不证明当前文件或设备状态。无对应安装回执的续期历史不会自动关联。") .font(.caption).foregroundStyle(.secondary)
                    }
                    if attentionOnly { Text("仅历史失败、待核对及需处理回执；不是实时待办列表。") .font(.caption).foregroundStyle(.secondary) }
                    if origin != nil {
                        Text("从指定安装或续期操作反查原签名产物；不根据当前计划或应用名称推定关联。") .font(.caption).foregroundStyle(.secondary)
                        if let originReceipt {
                            Button {
                                clearFilters(); originOnly = true
                            } label: {
                                SignerSettingsRow(title: "定位入口原回执", symbol: "scope", value: stageTitle(originReceipt.stage), subtitle: statusTitle(originReceipt.status) + " · " + originReceipt.date.formatted(date: .abbreviated, time: .shortened))
                            }.buttonStyle(.plain)
                            if originOnly { Button("显示该产物完整操作链") { clearFilters() } }
                        } else if !scopeUnavailable {
                            Text("未读取到唯一入口回执；不会以其他记录代替。") .font(.caption).foregroundStyle(.orange)
                        }
                    }
                    if scopeUnavailable { Text("原操作或签名回执已变化、缺失或不可读取。保留入口范围，不展示其他产物。") .font(.caption).foregroundStyle(.orange) }
                    if !scopeUnavailable {
                        if let values = dispositions {
                            let visibleScope = Set(metricRows.map(\.id))
                            let known = values.filter { visibleScope.contains($0.key) }.map(\.value)
                            Text("已记录 \(known.filter { $0 == .recorded }.count) · 待核对 \(known.filter { $0 == .review }.count)" + (resolvedPublication != nil ? " · 较早阶段 \(known.filter { $0 == .earlier }.count)" : "")) .font(.caption2).foregroundStyle(.secondary)
                        } else { Text("回执分类未知，不推定为空。") .font(.caption2).foregroundStyle(.orange) }
                        Text("显示 \(coverage.visibleCount) / \(coverage.loadedCount) 条范围内回执 · 筛选隐藏 \(coverage.hiddenCount) 条") .font(.caption).foregroundStyle(.secondary)
                        if !coverage.missingStages.isEmpty {
                            Text("无对应回执：" + coverage.missingStages.map(stageTitle).joined(separator: "、") + "；不代表阶段未开始或失败。") .font(.caption2).foregroundStyle(.secondary)
                        }
                        if !coverage.ambiguousStages.isEmpty {
                            Text("最新时间并列：" + coverage.ambiguousStages.map(stageTitle).joined(separator: "、") + "；保留候选，不推定先后。") .font(.caption2).foregroundStyle(.orange)
                        }
                    }
                    if !unreadable.isEmpty {
                        Text("部分记录不可读取：" + LocalReceiptProjection.Stage.allCases.filter { unreadable.contains($0) }.map(stageTitle).joined(separator: "、") + "；未计入统计。") .font(.caption).foregroundStyle(.orange)
                    }
                }.padding(16).signerHero().listRowBackground(Color.clear)
                if !attentionOnly {
                    Toggle("仅异常及待核对", isOn: $reviewOnly)
                        .onChange(of: reviewOnly) { value in if value { status = "all"; dispositionFilter = nil } }
                }
                if resolvedPublication != nil {
                    Toggle("仅各阶段最新回执", isOn: $latestPerStage)
                }
                Picker("历史时间", selection: $period) {
                    ForEach(HistoryPeriod.allCases) { value in Text(value.title).tag(value) }
                }
                if period != .all { Text("时间筛选只影响列表，不改变原产物各阶段最新回执的判定。") .font(.caption2).foregroundStyle(.secondary) }
                if stage != "all" || status != "all" || !query.isEmpty || period != .all || latestPerStage || reviewOnly || originOnly || dispositionFilter != nil {
                    Button("清除列表筛选") { clearFilters() }
                }
                Picker("操作", selection: $stage) {
                    Text("全部").tag("all")
                    ForEach(LocalReceiptProjection.Stage.allCases, id: \.rawValue) { Text(stageTitle($0)).tag($0.rawValue) }
                }
                Picker("回执位置与结果", selection: $dispositionFilter) {
                    Text("全部回执").tag(nil as LocalReceiptProjection.HistoryDisposition?)
                    ForEach(LocalReceiptProjection.HistoryDisposition.allCases.filter { resolvedPublication != nil || $0 != .earlier }) { value in
                        Text(value.label).tag(Optional(value))
                    }
                }.onChange(of: dispositionFilter) { value in
                    if value != nil { reviewOnly = false; latestPerStage = false }
                }
                Picker("结果", selection: $status) {
                    Text("全部").tag("all")
                    ForEach(LocalReceiptProjection.Status.allCases.filter { !attentionOnly || $0 != .recorded }, id: \.rawValue) { Text(statusTitle($0)).tag($0.rawValue) }
                }
            }
            if let publication = resolvedPublication, !scopeUnavailable && !attentionOnly {
                if let target = batchOrigins[publication.id] {
                    Section("原签名批次") { batchOriginLink(target) }
                } else if !batchSourceReadable {
                    Section("原签名批次") { Text("批次日志不可读取，不能确认原批次。") .font(.caption).foregroundStyle(.secondary) }
                }
                Section("原签名产物") {
                    if let digest = publication.outputSHA256 {
                        Text("历史 SHA-256：" + digest).font(.caption.monospaced()).textSelection(.enabled)
                    }
                    Text("签名组件：" + publication.bundleIDs.joined(separator: "、")).font(.caption).textSelection(.enabled)
                    Text("仅核对唯一已入库回执、原文件名、分类及完整 SHA-256；历史不会自动恢复入库或执行安装。") .font(.caption).foregroundStyle(.secondary)
                    Button { Task { await verifyArtifact(publication) } } label: {
                        SignerActionLabel(title: checkingArtifact ? "正在核对产物…" : "核对原签名产物", systemImage: "checkmark.shield")
                    }.disabled(checkingArtifact || phase != .active)
                    if verifiedArtifact != nil {
                        Button { openArtifactDetail() } label: { SignerActionLabel(title: "打开已核对的原文件详情", systemImage: "folder") }
                            .disabled(phase != .active)
                    }
                    if let artifactMessage { Text(artifactMessage).font(.caption).foregroundStyle(.secondary) }
                }
            }
            if resolvedPublication != nil && !scopeUnavailable && !attentionOnly {
                Section("原产物操作链 · 按阶段汇总") {
                    Text("依据已读取的历史日期，不代表实时完成状态；日期并列不推定先后。点击阶段筛选原回执。") .font(.caption).foregroundStyle(.secondary)
                    Button {
                        showLatestReview()
                    } label: {
                        SignerSettingsRow(title: "各阶段最新异常", symbol: "exclamationmark.circle", value: String(latestReviewIDs.count), subtitle: "含时间并列候选 · 无回执或不可读取阶段不计为失败")
                    }.buttonStyle(.plain)
                    ForEach(summaries) { summary in
                        Button {
                            clearFilters(); stage = summary.stage.rawValue
                        } label: {
                            SignerSettingsRow(title: stageTitle(summary.stage), symbol: summary.ambiguous || summary.exceptionCount > 0 ? "exclamationmark.circle" : "clock", value: summaryText(summary), subtitle: "已读取 \(summary.count) 条 · 异常 \(summary.exceptionCount) 条")
                        }.buttonStyle(.plain)
                    }
                    Button("显示完整操作链") { clearFilters() }
                }
            }
            Section("已读取的回执 · \(visible.count)") {
                if let chainMessage { Text(chainMessage).font(.caption).foregroundStyle(.orange) }
                if visible.isEmpty {
                    Text(scopeUnavailable ? "原入口不可读取；不会展示其他产物。" : metricRows.isEmpty ? "当前入口范围没有已读取的回执。" : "当前筛选无匹配回执，可清除筛选；历史未删除。") .foregroundStyle(.secondary)
                }
                ForEach(visible) { row in
                    VStack(alignment: .leading, spacing: 6) {
                    NavigationLink {
                        switch row.stage {
                        case .signing, .publication: LocalSigningHistoryView(vault: vault, recordID: row.recordID)
                        case .installation: LocalInstallView(vault: vault, initialReceiptID: row.recordID)
                        case .renewal: LocalFreeRenewalView(vault: vault, focusID: row.recordID, attemptID: row.operationID)
                        }
                    } label: {
                        SignerSettingsRow(title: row.title, symbol: row.status == .recorded ? "checkmark.circle" : "clock", value: stageTitle(row.stage), subtitle: (originReceipt?.id == row.id ? "入口原回执 · " : "") + row.detail + (resolvedPublication != nil && tiedLatestIDs.contains(row.id) ? " · 最新时间并列" : "") + " · " + row.date.formatted(date: .abbreviated, time: .shortened))
                    }
                    if row.stage == .signing || row.stage == .publication, let target = batchOrigins[row.recordID] {
                        batchOriginLink(target)
                    }
                    if origin == nil && resolvedPublication != nil && (row.stage == .installation || row.stage == .renewal) {
                        Button { openExactLinkedReceipt(row) } label: { SignerActionLabel(title: "核对并定位原操作回执", systemImage: "scope") }
                            .buttonStyle(.borderless).disabled(phase != .active)
                    }
                    if let classification = historyClassifications?[row.id] {
                        Text(classification.label).font(.caption2).foregroundStyle(.secondary)
                    }
                    if originReceipt == row, let publication = resolvedPublication {
                        Button { Task { await verifyArtifact(publication) } } label: {
                            SignerActionLabel(title: checkingArtifact ? "正在核对原文件…" : "核对该操作的原签名文件", systemImage: "checkmark.shield")
                        }.buttonStyle(.borderless).disabled(checkingArtifact || phase != .active)
                        if verifiedArtifact != nil {
                            Button { openArtifactDetail() } label: { SignerActionLabel(title: "查看该操作已核对的文件详情", systemImage: "folder") }
                                .buttonStyle(.borderless).disabled(phase != .active)
                        }
                    }
                    if globalScope {
                        Button { openChain(row) } label: { SignerActionLabel(title: "原产物操作链", systemImage: "link") }
                            .buttonStyle(.borderless).disabled(phase != .active)
                        if let pin = row.renewalAttempt?.sourceInstallation {
                            Button { openRenewalSource(row) } label: {
                                SignerActionLabel(title: "核对续期前的原安装与签名产物", systemImage: "clock.arrow.circlepath")
                            }.buttonStyle(.borderless).disabled(phase != .active)
                            Text("原安装操作：" + pin.operationID.uuidString).font(.caption2.monospaced()).textSelection(.enabled)
                        }
                    }
                    }
                }
            }
        }.navigationTitle("本机操作历史")
            .navigationDestination(isPresented: $showSource) {
                if let entry = sourceTarget, let sourceAttempt {
                    AnyView(LocalReceiptHistoryView(vault: vault, publication: entry.publication, origin: entry.origin,
                              expectedOriginReceipt: entry.receipt, expectedSourceAttempt: sourceAttempt))
                }
            }
            .navigationDestination(isPresented: $showChain) { chainDestination }
            .onChange(of: showChain) { value in if !value { chainTarget = nil; chainExpectedPublication = nil; chainExpectedReceipt = nil } }
            .navigationDestination(isPresented: $showArtifactDetail) {
                if let target = detailTarget {
                    AnyView(ArchiveDetailView(file: target.file, vault: vault, expectedFile: target.approval))
                }
            }
            .onChange(of: showArtifactDetail) { value in if !value { detailTarget = nil } }
            .searchable(text: $query, prompt: "文件、应用、记录 ID 或结果")
             .onAppear {
                if !initialApplied {
                    initialApplied = true
                    if globalScope, let initialStage { stage = initialStage.rawValue }
                    if initialReview { reviewOnly = true; latestPerStage = publication != nil || origin != nil }
                    else if origin != nil { originOnly = true }
                }
                reload()
            }.refreshable { reload() }
            .onDisappear { invalidateArtifact() }
            .onChange(of: phase) { value in if value == .active { reload() } else { invalidateArtifact() } }
    }
    private func batchOriginLink(_ target: LocalBatchSigningJournal.ReceiptOrigin) -> some View {
        NavigationLink {
            AnyView(LocalBatchSigningView(vault: vault, initialBatchID: target.batchID, initialRowID: target.record.id, expectedReceipt: target.record))
        } label: { SignerActionLabel(title: "定位原签名批次行", systemImage: "scope") }
        .disabled(phase != .active)
    }
    private func invalidateArtifact() { artifactRevision = UUID(); artifactApproval = nil; artifactMessage = nil }
    private func verifyArtifact(_ approved: LocalSignRecord) async {
        guard !checkingArtifact, !scopeUnavailable, resolvedPublication == approved, phase == .active else { return }
        let expectedOrigin = originReceipt
        invalidateArtifact(); let captured = artifactRevision
        vault.refresh()
        guard let locator = locateArtifact(approved) else { artifactMessage = "原回执尚未入库、不可读取或文件身份冲突；不替换其他产物。"; return }
        checkingArtifact = true; defer { checkingArtifact = false }
        let snapshot = await Task.detached(priority: .utility) { () -> LocalFileDeletionApproval? in
            guard let approval = LocalFileDeletionApproval.capture(locator.url),
                  let digest = try? PersonalSignRequest.digest(locator.url), digest == locator.digest, approval.unchanged else { return nil }
            return approval
        }.value
        guard captured == artifactRevision, phase == .active, !Task.isCancelled else { return }
        // Re-resolve the original install/renewal origin as well as publication.
        vault.refresh(); reload()
        guard !scopeUnavailable, resolvedPublication == approved, originReceipt == expectedOrigin, locateArtifact(approved) == locator,
              let snapshot, snapshot.unchanged else {
            artifactMessage = "原回执、文件或摘要不一致；未提供文件详情。"; return
        }
        artifactApproval = snapshot; artifactMessage = "原产物摘要已核对，可进入本机文件详情。"
    }
    private func openArtifactDetail() {
        guard let approved = resolvedPublication, let approval = artifactApproval, phase == .active else { return }
        let expectedOrigin = originReceipt
        vault.refresh(); reload()
        guard !scopeUnavailable, resolvedPublication == approved, originReceipt == expectedOrigin, let locator = locateArtifact(approved),
              locator.url == approval.url, approval.unchanged,
              vault.files.filter({ $0.url == approval.url }).count == 1,
              let file = vault.files.first(where: { $0.url == approval.url && vault.classification($0) == "local-experimental-signed" }) else {
            artifactMessage = "原文件或回执已变化；请重新核对。"; return
        }
        // Keep an immutable navigation target separate from the verification
        // UI so clearing the latter on disappearance does not pop the detail.
        detailTarget = .init(file: file, approval: approval); showArtifactDetail = true
    }
    private func reload() {
        invalidateArtifact()
        periodAnchor = Date()
        var loaded: [LocalReceiptProjection] = []
        var missing = Set<LocalReceiptProjection.Stage>()
        scopeUnavailable = publication != nil || origin != nil
        resolvedPublication = nil
        batchOrigins = [:]; batchSourceReadable = true
        // Resolve the reverse link from fresh journals, not a mutable view cache.
        let installSource = try? LocalDeviceInstaller.shared.recordedInstalls()
        renewal.reload()
        var publication = self.publication
        do {
            let history = try vault.signHistory().load(), pending = try vault.manualPublications().pending()
            if let origin {
                if let installSource {
                    publication = LocalReceiptProjection.publication(for: origin, history: history, pending: pending, installs: installSource,
                        plans: renewal.plansReadable ? renewal.plans : [])
                    if let expected = self.publication, publication != expected { publication = nil }
                    if let expectedSourceAttempt {
                        let current = LocalReceiptProjection.renewalSource(for: expectedSourceAttempt, history: history,
                            pending: pending, installs: installSource, plans: renewal.plansReadable ? renewal.plans : [])
                        if current?.origin != origin || current?.publication != publication { publication = nil }
                    }
                } else { publication = nil; missing.insert(.installation) }
                if !renewal.plansReadable { missing.insert(.renewal) }
            }
            if let records = LocalReceiptProjection.publications(history: history, pending: pending) {
                if let publication {
                    if LocalReceiptProjection.exactPublication(publication, history: history, pending: pending) {
                        scopeUnavailable = false
                        resolvedPublication = publication
                        loaded += records.filter { $0.recordID == publication.id }
                    }
                } else if origin == nil { loaded += records }
            } else { missing.formUnion([.signing, .publication]) }
            if !scopeUnavailable {
                if let root = try? vault.signHistory().file.deletingLastPathComponent().appendingPathComponent("batch-signing", isDirectory: true),
                   let batches = try? LocalBatchSigningJournal.Store(directory: root).all(),
                   let batchIndex = LocalBatchSigningJournal.ReceiptOriginIndex(batches),
                   let publicationIndex = LocalReceiptProjection.PublicationIndex(history: history, pending: pending) {
                    for row in loaded where row.stage == .signing || row.stage == .publication {
                        if let record = publicationIndex.exact(row.recordID),
                           let target = batchIndex.origin(record) {
                            batchOrigins[row.recordID] = target
                        }
                    }
                } else { batchSourceReadable = false }
            }
        } catch { missing.formUnion([.signing, .publication]); batchSourceReadable = false }
        guard !scopeUnavailable else { rows = []; unreadable = missing; return }
        var installs: [LocalInstallRecord]?
        if let source = installSource {
            if let records = LocalReceiptProjection.installations(source) {
                installs = source
                if let publication {
                    if let linked = LocalReceiptProjection.linkedInstallations(publication, records: source) {
                        let ids = Set(linked.map(\.id))
                        loaded += records.filter { ids.contains($0.recordID) }
                    } else { missing.insert(.installation) }
                } else { loaded += records }
            } else { missing.insert(.installation) }
        } else { missing.insert(.installation) }
        if renewal.plansReadable {
            if let publication {
                if let installs, let records = LocalReceiptProjection.linkedRenewals(publication, installs: installs, plans: renewal.plans) { loaded += records }
                else { missing.insert(.renewal) }
            } else if let records = LocalReceiptProjection.renewals(renewal.plans) { loaded += records }
            else { missing.insert(.renewal) }
        } else { missing.insert(.renewal) }
        guard LocalReceiptProjection.matchesExpectedOrigin(expectedOriginReceipt, origin: origin, rows: loaded) else {
            scopeUnavailable = true; resolvedPublication = nil; batchOrigins = [:]; rows = []; unreadable = missing
            return
        }
        rows = LocalReceiptProjection.ordered(loaded); unreadable = missing
    }
}
