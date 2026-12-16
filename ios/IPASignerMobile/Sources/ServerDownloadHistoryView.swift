import SwiftUI

/// A history browser, not a transfer queue. Opening an old file requires a
/// user-requested recheck of the exact server artifact and original local bytes.
@MainActor struct ServerDownloadHistoryView: View {
    @ObservedObject var client: MobileAPIClient
    @ObservedObject var vault: DocumentVault
    let epoch: UUID
    var artifactKeys: Set<String>? = nil
    var batchID: UUID? = nil
    var batchSlot: ServerDownloadRecord.BatchContext? = nil
    var initialReview = false
    var initialBatchReview = false
    var initialDisposition: ServerDownloadHistorySnapshot.Disposition? = nil
    @State private var batchReceiptsOnly = false
    @State private var initialApplied = false
    @State private var period = HistoryPeriod.all
    @State private var periodAnchor = Date()
    @State private var selectedBatch: UUID? = nil
    @State private var latestOnly = false
    @State private var reviewOnly = false
    @State private var reviewBatchesOnly = false
    @State private var dispositionFilter: ServerDownloadHistorySnapshot.Disposition? = nil
    @Environment(\.scenePhase) private var phase
    @Environment(\.dynamicTypeSize) private var dynamicType
    @State private var records: [ServerDownloadRecord]?
    @State private var snapshot: ServerDownloadHistorySnapshot?
    private var batches: [ServerDownloadBatchSummary] { snapshot?.batches ?? [] }
    private var batchByID: [UUID: ServerDownloadBatchSummary] { snapshot?.batchByID ?? [:] }
    @State private var verified: [UUID: LocalFileDeletionApproval] = [:]
    @State private var query = ""
    @State private var filter = "all"
    @State private var category = "all"
    @State private var checking: UUID?
    @State private var notice: String?
    @State private var viewRevision = UUID()
    private var current: Bool { epoch == client.signingSessionEpoch && client.catalog != nil }
    private var scoped: [ServerDownloadRecord] {
        snapshot?.scoped(batchID: batchID ?? selectedBatch) ?? []
    }
    private var scopedBatches: [ServerDownloadBatchSummary] {
        snapshot?.summaries(batchID: batchID ?? selectedBatch) ?? []
    }
    private var activeBatch: ServerDownloadBatchSummary? {
        guard let id = batchID ?? selectedBatch else { return nil }
        return batchByID[id]
    }
    private var reviewRows: [ServerDownloadRecord] {
        snapshot?.reviewRows(batchID: batchID ?? selectedBatch, batchOnly: batchReceiptsOnly) ?? []
    }
    private var reviewSummary: ServerDownloadReviewSummary {
        ServerDownloadReviewSummary.make(reviewRows, batches: scopedBatches)
    }
    private var attemptOverview: ServerDownloadHistorySnapshot.Overview? {
        snapshot?.overview(batchID: batchID ?? selectedBatch, batchOnly: batchReceiptsOnly)
    }
    private func disposition(_ row: ServerDownloadRecord) -> ServerDownloadHistorySnapshot.Disposition? {
        snapshot?.disposition(row, batchID: batchID ?? selectedBatch)
    }
    private var visibleBatches: [ServerDownloadBatchSummary] {
        batches.filter { !reviewBatchesOnly || $0.needsReview }
    }
    private var coverage: ServerDownloadCoverage {
        ServerDownloadCoverage.make(scoped: scoped, visible: visible, batches: scopedBatches)
    }
    private var hasFilters: Bool {
        batchReceiptsOnly || category != "all" || filter != "all" || period != .all || !query.isEmpty || selectedBatch != nil || latestOnly || reviewOnly || reviewBatchesOnly || dispositionFilter != nil
    }
    /// Reset presentation only: the caller's immutable artifactKeys, batchID
    /// and epoch are never replaced by the clear or batch navigation actions.
    private func clearFilters() {
        category = "all"; filter = "all"; query = ""; period = .all
        selectedBatch = nil; latestOnly = false; reviewOnly = false; reviewBatchesOnly = false; batchReceiptsOnly = false; dispositionFilter = nil
    }
    private func openReview() {
        let batch = selectedBatch, batchOnly = batchReceiptsOnly
        clearFilters(); selectedBatch = batch; batchReceiptsOnly = batchOnly; reviewOnly = true; reviewBatchesOnly = true
    }
    private func needsReview(_ row: ServerDownloadRecord) -> Bool {
        // Use scoped latest batch outcomes; an earlier failed retry is not a current exception.
        if let context = row.batch, let summary = batchByID[context.id] {
            return summary.reviewAttemptIDs.contains(row.id)
        }
        return row.state != .saved
    }
    private var visible: [ServerDownloadRecord] {
        let activeBatch = self.activeBatch
        return scoped.filter { (!batchReceiptsOnly || $0.batch != nil) && (dispositionFilter == nil || disposition($0) == dispositionFilter) && period.includes($0.startedAt, asOf: periodAnchor) && (category == "all" || $0.kind == category) && (!reviewOnly || needsReview($0)) && (!latestOnly || activeBatch == nil || activeBatch?.latestAttemptIDs.contains($0.id) == true) && (filter == "all" || $0.state.rawValue == filter) &&
            RecordSearch.matches(query, fields: [$0.recordID, $0.id.uuidString, $0.kind, ServerArtifactKind(rawValue: $0.kind)?.label ?? "", $0.file?.name ?? "", $0.batch?.id.uuidString ?? "", stateTitle($0.state), disposition($0)?.label ?? "", needsReview($0) ? "异常 待核对" : ""]) }
    }
    private func stateTitle(_ state: ServerDownloadRecord.State) -> String {
        switch state {
        case .saved: return "历史已入库"
        case .started: return "结果未确认"
        case .failed: return "未取得成功回执"
        }
    }
    @ViewBuilder private var metrics: some View {
        SignerMetric(title: "历史入库", value: records == nil ? "—" : String(reviewRows.filter { $0.state == .saved }.count))
        SignerMetric(title: "结果未确认", value: records == nil ? "—" : String(reviewRows.filter { $0.state == .started }.count))
        SignerMetric(title: "未成功", value: records == nil ? "—" : String(reviewRows.filter { $0.state == .failed }.count))
    }
    var body: some View {
        List {
            if current {
                Section {
                    VStack(alignment: .leading, spacing: 12) {
                        Label("下载与入库历史", systemImage: "tray.full").font(.title2.bold())
                        if dynamicType.isAccessibilitySize { VStack(spacing: 8) { metrics } }
                        else { HStack(spacing: 8) { metrics } }
                        Text("记录保存在本机，按服务器隔离。历史入库不代表当前文件可用；不自动下载、签名、安装或续期。") .font(.caption).foregroundStyle(.secondary)
                        Text("上方统计当前回执类别内的历史尝试；批次最新结果按原选择项及记录开始时间统计。下方覆盖仍按固定入口范围。") .font(.caption2).foregroundStyle(.secondary)
                        if let overview = attemptOverview {
                            Text("最新已入库 \(overview.latestRecorded) · 最新待核对 \(overview.latestReview) · 较早尝试 \(overview.earlier)").font(.caption).foregroundStyle(.secondary)
                            if !batchReceiptsOnly {
                                Text("独立尝试：已记录 \(overview.independentRecorded) · 待核对 \(overview.independentReview)").font(.caption2).foregroundStyle(.secondary)
                            }
                            if let keys = artifactKeys, batchID == nil, selectedBatch == nil, batchSlot == nil, !batchReceiptsOnly {
                                Text("入口身份无已读回执：\(keys.subtracting(Set(scoped.map(\.artifactKey))).count) 项；不代表未开始或失败。") .font(.caption2).foregroundStyle(.secondary)
                            }
                            Button { openReview() } label: {
                                SignerSettingsRow(title: "最新异常回执", symbol: "exclamationmark.circle", value: String(reviewSummary.reviewAttemptIDs.count), subtitle: "包含并列候选；涉及批次 \(reviewSummary.batchesWithReceipts) 个")
                            }.buttonStyle(.plain)
                            Text("显示 \(coverage.visibleAttempts) / \(coverage.loadedAttempts) 条范围内回执 · 筛选隐藏 \(coverage.hiddenAttempts) 条") .font(.caption).foregroundStyle(.secondary)
                            if coverage.selectedSlots > 0 {
                                Text("原批次选择项：已记录 \(coverage.recordedSlots)/\(coverage.selectedSlots) · 范围内未记录 \(coverage.unrecordedSlots) · 并列候选 \(coverage.ambiguousCandidates) 条") .font(.caption2).foregroundStyle(.secondary)
                            }
                            if coverage.independentAttempts > 0 { Text("另有 \(coverage.independentAttempts) 条无批次关联回执，不计入选择项覆盖或仅批次统计。") .font(.caption2).foregroundStyle(.secondary) }
                            if reviewSummary.batchesWithUnrecorded > 0 {
                                Text("\(reviewSummary.batchesWithUnrecorded) 个批次存在当前范围未记录项；可能在范围外，不计为失败回执。") .font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                        if snapshot == nil { Text("回执覆盖未知：历史不可读取或当前会话未确认；不以零项代替。") .font(.caption).foregroundStyle(.orange) }
                        if artifactKeys != nil { Text("仅显示入口指定的精确类别与记录 ID。") .font(.caption).foregroundStyle(.secondary) }
                        if let slot = batchSlot {
                            Label("原选择第 \(slot.position)/\(slot.selectedCount) 项 · 保留全部尝试", systemImage: "scope").font(.subheadline.weight(.medium))
                            Text("本入口只显示指定批次、原选择位置及文件身份；没有回执不代表失败。") .font(.caption2).foregroundStyle(.secondary)
                        }
                        if let id = batchID ?? selectedBatch {
                            Text("批次 " + id.uuidString).font(.caption2.monospaced()).textSelection(.enabled)
                            if let batch = activeBatch {
                                Text("当前范围已记录 \(batch.startedCount)/\(batch.selectedCount) 个原选择项 · \(batch.attemptCount) 次尝试。未记录项状态未知，不代表未开始或失败。") .font(.caption).foregroundStyle(.secondary)
                                if artifactKeys != nil { Text("分母为原批次总数；范围外的回执未计入，不代表缺失。") .font(.caption2).foregroundStyle(.secondary) }
                                Text("最新结果（按原选择项）：入库 \(batch.latestSavedCount) · 未成功 \(batch.latestFailedCount) · 待核对 \(batch.latestUnknownCount)") .font(.subheadline.weight(.medium))
                                if batch.unrecordedCount > 0 { Text("当前范围未记录 \(batch.unrecordedCount) 项；可能在范围外，不代表任务未开始。") .font(.caption).foregroundStyle(.secondary) }
                                if !batch.ambiguousAttemptIDs.isEmpty { Text("最新尝试时间相同，无法确定先后；全部候选回执保留并计为待核对。") .font(.caption).foregroundStyle(.orange) }
                            }
                        }
                    }.padding(16).signerHero().listRowBackground(Color.clear)
                    if let warning = client.downloadHistoryWarning { Text(warning).font(.caption).foregroundStyle(.orange) }
                    if let notice { Text(notice).font(.caption).foregroundStyle(.secondary) }
                    if batchID == nil && (!batches.isEmpty || selectedBatch != nil) {
                        Picker("批次", selection: $selectedBatch) {
                            Text("全部尝试").tag(nil as UUID?)
                            if let selectedBatch, !batches.contains(where: { $0.id == selectedBatch }) {
                                Text("原批次不可读取").tag(Optional(selectedBatch))
                            }
                            ForEach(batches) { batch in
                                Text(String(batch.id.uuidString.prefix(8)) + " · " + batch.latestAt.formatted(date: .abbreviated, time: .shortened)).tag(Optional(batch.id))
                            }
                        }.pickerStyle(.menu)
                    }
                    if activeBatch != nil {
                        Toggle("仅显示各项最新尝试", isOn: $latestOnly)
                    }
                    if batchID == nil {
                        Toggle("仅批次回执", isOn: $batchReceiptsOnly)
                            .onChange(of: batchReceiptsOnly) { value in
                                if value && (dispositionFilter == .independentRecorded || dispositionFilter == .independentReview) { dispositionFilter = nil }
                            }
                        if batchReceiptsOnly { Text("不显示独立下载尝试；原入口文件范围不变。") .font(.caption2).foregroundStyle(.secondary) }
                    }
                    Toggle("仅最新异常 / 待核对回执", isOn: $reviewOnly)
                        .onChange(of: reviewOnly) { value in if value { filter = "all"; dispositionFilter = nil } }
                    if reviewOnly { Text("包括最新失败、结果未确认及时间并列候选；不将较早失败当成最新异常。未记录项没有可显示的回执。") .font(.caption).foregroundStyle(.secondary) }
                    Picker("历史时间", selection: $period) {
                        ForEach(HistoryPeriod.allCases) { value in Text(value.title).tag(value) }
                    }
                    if period != .all { Text("时间范围仅筛选回执列表，不改变批次最新判定或上方汇总。") .font(.caption2).foregroundStyle(.secondary) }
                    if hasFilters {
                        Button("清除列表筛选") { clearFilters() }
                    }
                    Picker("文件类别", selection: $category) {
                        Text("全部").tag("all")
                        ForEach(ServerArtifactKind.allCases) { kind in Text(kind.label).tag(kind.rawValue) }
                    }
                    Picker("尝试位置与结果", selection: $dispositionFilter) {
                        Text("全部尝试").tag(nil as ServerDownloadHistorySnapshot.Disposition?)
                        ForEach(ServerDownloadHistorySnapshot.Disposition.allCases.filter { !batchReceiptsOnly || ($0 != .independentRecorded && $0 != .independentReview) }) { item in
                            Text(item.label).tag(Optional(item))
                        }
                    }.onChange(of: dispositionFilter) { value in
                        if value != nil { reviewOnly = false; latestOnly = false }
                    }
                    Picker("回执原结果", selection: $filter) {
                        Text("全部").tag("all")
                        ForEach(ServerDownloadRecord.State.allCases, id: \.rawValue) { state in Text(stateTitle(state)).tag(state.rawValue) }
                    }
                }
                if batchID == nil && selectedBatch == nil && !batches.isEmpty {
                    Section("批次概览") {
                        Toggle("仅需关注的批次", isOn: $reviewBatchesOnly)
                        Text("待核对回执与覆盖缺口分开显示；缺口可能属于入口范围外，不等于失败。") .font(.caption2).foregroundStyle(.secondary)
                        if visibleBatches.isEmpty { Text("当前范围没有匹配批次。") .foregroundStyle(.secondary) }
                        ForEach(visibleBatches) { batch in
                            Button {
                                let review = reviewBatchesOnly
                                clearFilters(); selectedBatch = batch.id; latestOnly = true; reviewOnly = review
                            } label: {
                                SignerSettingsRow(title: String(batch.id.uuidString.prefix(8)) + " · " + (ServerArtifactKind(rawValue: batch.kind)?.label ?? batch.kind), symbol: "square.stack.3d.up", value: "\(batch.startedCount)/\(batch.selectedCount)", subtitle: "最新入库 \(batch.latestSavedCount) · 未成功 \(batch.latestFailedCount) · 待核对 \(batch.latestUnknownCount) · \(batch.attemptCount) 次尝试")
                            }.buttonStyle(.plain)
                            if batch.reviewAttemptIDs.isEmpty && batch.unrecordedCount > 0 {
                                Text("仅覆盖缺口：没有已读待核对回执") .font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                Section("下载回执 · \(visible.count)") {
                    if records == nil { Text("历史不可读取，不覆盖原记录。") .foregroundStyle(.secondary) }
                    else if visible.isEmpty {
                        Text(scoped.isEmpty ? "当前入口范围无已记录下载回执。" : "当前筛选无匹配回执，可清除筛选；历史未删除。") .foregroundStyle(.secondary)
                    }
                    ForEach(visible) { row in receiptRow(row) }
                }
            } else { Text("服务器会话已切换，请返回工作台。") .foregroundStyle(.secondary) }
        }
        .navigationTitle("下载历史")
        .searchable(text: $query, prompt: "记录 ID、尝试 ID、批次或结果")
        .onAppear {
            if !initialApplied {
                initialApplied = true
                if initialReview { reviewOnly = true; reviewBatchesOnly = true }
                if initialBatchReview { batchReceiptsOnly = true; reviewOnly = true; reviewBatchesOnly = true }
                dispositionFilter = initialDisposition
            }
            reload()
        }
        .refreshable { reload() }
        .onDisappear { invalidateVerification() }
        .onChange(of: client.downloadHistoryRevision) { _ in reload() }
        .onChange(of: client.signingSessionEpoch) { _ in records = nil; snapshot = nil; invalidateVerification(); notice = nil }
        .onChange(of: phase) { value in if value != .active { records = nil; snapshot = nil; invalidateVerification() } else { reload() } }
    }
    @ViewBuilder private func receiptRow(_ row: ServerDownloadRecord) -> some View {
        let kind = ServerArtifactKind(rawValue: row.kind)
        VStack(alignment: .leading, spacing: 6) {
            Label(kind?.label ?? row.kind, systemImage: kind?.symbol ?? "doc").font(.headline)
            Text(row.recordID).font(.caption2.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
            if let batch = row.batch {
                Text("批次 " + String(batch.id.uuidString.prefix(8)) + " · 原选择第 \(batch.position)/\(batch.selectedCount) 项").font(.caption2).foregroundStyle(.secondary)
                if let summary = batchByID[batch.id] {
                    if summary.ambiguousAttemptIDs.contains(row.id) {
                        Label("最新顺序待核对", systemImage: "exclamationmark.circle").font(.caption2).foregroundStyle(.orange)
                    } else if summary.latestAttemptIDs.contains(row.id) {
                        Label("该项最新尝试", systemImage: "clock").font(.caption2).foregroundStyle(.secondary)
                    } else { Text("较早尝试 · 保留原回执").font(.caption2).foregroundStyle(.secondary) }
                }
            } else { Text("独立或旧版尝试 · 无批次关联").font(.caption2).foregroundStyle(.secondary) }
            if let value = disposition(row) { Text(value.label).font(.caption2).foregroundStyle(.secondary) }
            Text(row.startedAt.formatted(date: .abbreviated, time: .shortened)).font(.caption2).foregroundStyle(.secondary)
            Text("尝试 " + row.id.uuidString).font(.caption2.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
            if let batch = row.batch, batchSlot == nil {
                NavigationLink {
                    AnyView(ServerDownloadHistoryView(client: client, vault: vault, epoch: epoch, artifactKeys: [row.artifactKey], batchID: batch.id, batchSlot: batch))
                } label: { Label("查看此选择项全部尝试", systemImage: "clock.arrow.circlepath") }
            }
            if let kind {
                NavigationLink {
                    AnyView(ServerReceiptArtifactView(record: row, kind: kind, client: client, vault: vault, epoch: epoch))
                } label: { SignerActionLabel(title: "定位服务器原记录", systemImage: "doc.text.magnifyingglass") }
            }
            Label(stateTitle(row.state), systemImage: row.state == .saved ? "checkmark.circle" : "exclamationmark.circle").font(.caption)
            if row.state == .saved, let kind {
                if let approval = verified[row.id], let file = vault.downloadedFile(.init(id: row.artifactKey, approval: approval, classification: kind.vaultClassification), in: [.init(id: row.artifactKey, approval: approval, classification: kind.vaultClassification)]) {
                    NavigationLink { ArchiveDetailView(file: file, vault: vault, client: client, expectedFile: approval) } label: {
                        SignerActionLabel(title: "查看已核对的本机副本", icon: "ActionFolder")
                    }
                    ShareLink(item: file.url) { Label("导出已核对 IPA", systemImage: "square.and.arrow.up") }
                } else {
                    Button { Task { await verify(row) } } label: {
                        SignerActionLabel(title: checking == row.id ? "正在核对…" : "核对原记录与本机副本", systemImage: "checkmark.shield")
                    }.buttonStyle(.borderless).disabled(checking != nil || phase != .active)
                }
            } else {
                Text("仅保留原结果；若需重新下载，请从当前服务器文件库明确选择。") .font(.caption2).foregroundStyle(.secondary)
            }
        }.padding(.vertical, 5)
    }
    private func invalidateVerification() { viewRevision = UUID(); verified.removeAll() }
    private func reload() {
        periodAnchor = Date(); invalidateVerification(); notice = nil; vault.refresh()
        snapshot = nil
        guard current, phase == .active else { records = nil; return }
        do {
            let loaded = try client.downloadRecords(expectedEpoch: epoch)
            guard let next = ServerDownloadHistorySnapshot(records: loaded, artifactKeys: artifactKeys, batchSlot: batchSlot) else {
                records = nil; notice = "下载历史或原选择项身份不一致；未修改原记录。"; return
            }
            records = loaded; snapshot = next
        }
        catch { records = nil; notice = "无法读取下载历史；未修改原记录。" }
    }
    private func verify(_ row: ServerDownloadRecord) async {
        guard current, phase == .active, checking == nil, records?.contains(row) == true else { return }
        let revision = viewRevision
        checking = row.id; verified.removeValue(forKey: row.id); notice = nil
        defer { checking = nil }
        do {
            let approval = try await client.verifyHistoricalDownload(row, vault: vault, expectedEpoch: epoch)
            guard revision == viewRevision, current, phase == .active, !Task.isCancelled, records?.contains(row) == true else { return }
            verified[row.id] = approval
        } catch { if current && revision == viewRevision { notice = "无法核对该原始记录或本机文件，历史保留；没有替换或重新下载。" } }
    }
}

/// The original receipt is immutable. Resolve fresh server metadata on the
/// user's explicit lookup, then allow entry to the existing normal detail.
@MainActor private struct ServerReceiptArtifactView: View {
    let record: ServerDownloadRecord
    let kind: ServerArtifactKind
    @ObservedObject var client: MobileAPIClient
    @ObservedObject var vault: DocumentVault
    let epoch: UUID
    @Environment(\.scenePhase) private var phase
    @State private var item: ServerLibraryItem?
    @State private var detailTarget: ServerLibraryItem?
    @State private var showDetail = false
    @State private var busy = false
    @State private var message: String?
    @State private var revision = UUID()
    private var current: Bool { epoch == client.signingSessionEpoch && client.catalog != nil && kind.rawValue == record.kind }
    var body: some View {
        List {
            Section("历史入口") {
                Label(kind.label, systemImage: kind.symbol).font(.headline)
                Text(record.recordID).font(.caption.monospaced()).textSelection(.enabled)
                Text("尝试 " + record.id.uuidString).font(.caption2.monospaced()).textSelection(.enabled)
                Text("只定位当前服务器的原类别与记录 ID，不证明历史文件字节仍一致，不自动下载或执行任务。") .font(.caption).foregroundStyle(.secondary)
            }
            if current {
                Section("当前记录") {
                    Button { Task { await resolve() } } label: {
                        SignerActionLabel(title: busy ? "正在定位…" : "查询当前服务器记录", systemImage: "magnifyingglass")
                    }.disabled(busy || phase != .active)
                    if let item, item.id == record.recordID {
                        LabeledContent("名称", value: item.title)
                        LabeledContent("Bundle ID", value: item.bundle_id)
                        LabeledContent("版本", value: item.version)
                        if let state = item.file_state { LabeledContent("原件状态", value: OriginalFileState.label(state)) }
                        Button {
                            guard current, phase == .active, self.item?.id == record.recordID else { return }
                            detailTarget = item; showDetail = true
                        } label: { SignerActionLabel(title: "进入当前文件详情", systemImage: "folder") }.disabled(phase != .active)
                        Text("文件详情使用现有授权和操作确认；历史回执本身不提供执行授权。") .font(.caption2).foregroundStyle(.secondary)
                    }
                    if let message { Text(message).font(.caption).foregroundStyle(.secondary) }
                }
            } else { Text("服务器会话已切换，请返回工作台。") .foregroundStyle(.secondary) }
        }.navigationTitle("定位原记录")
        .navigationDestination(isPresented: $showDetail) {
            if let target = detailTarget {
                AnyView(ServerArtifactDetail(item: target, kind: kind, client: client, vault: vault, sourceEpoch: epoch))
            }
        }
        .onChange(of: showDetail) { value in if !value { detailTarget = nil } }
        .onChange(of: client.signingSessionEpoch) { _ in invalidate() }
        .onChange(of: client.downloadHistoryRevision) { _ in invalidate() }
        .onChange(of: phase) { value in if value != .active { invalidate() } }
        .onDisappear { invalidate() }
    }
    private func invalidate() { revision = UUID(); item = nil; message = nil }
    private func resolve() async {
        guard current, phase == .active, !busy else { return }
        invalidate(); let captured = revision
        busy = true; defer { busy = false }
        do {
            let result = try await client.historicalLibraryItem(record, expectedEpoch: epoch)
            guard current, phase == .active, captured == revision, !Task.isCancelled else { return }
            item = result
            if result == nil { message = "原记录未在当前文件库找到（可能已移除或不在可下载范围）；保留历史，不替换其他记录。" }
        } catch {
            if current, captured == revision { message = "原记录或历史已变化、不可读取；未提供其他文件入口。" }
        }
    }
}

/// Shared read-only coverage summary. The caller supplies all loaded identities,
/// not just search results. Unreadable journals are not empty journals.
@MainActor struct ServerDownloadScopeCoverageView: View {
    @ObservedObject var client: MobileAPIClient
    let epoch: UUID
    let artifactKeys: Set<String>?
    let loadedKeys: Set<String>?
    let index: [String: ServerDownloadTaskSummary]?
    var title = "全部已加载"
    @Environment(\.scenePhase) private var phase
    private var current: Bool { epoch == client.signingSessionEpoch && client.catalog != nil && phase == .active }
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if current, let result = ServerDownloadTaskSummary.coverage(keys: artifactKeys, loadedKeys: loadedKeys, index: index) {
                LabeledContent(title + " · 有回执", value: "\(result.withReceipts) / \(result.loaded)")
                LabeledContent(title + " · 无回执 / 待核对", value: "\(result.withoutReceipts) / \(result.reviewArtifacts)")
                Text("本机已读 \(result.attempts) 次尝试；无回执不代表失败或未开始。仅统计当前已加载身份，不代表服务器全量历史、文件仍存在或任务完成。")
                    .font(.caption2).foregroundStyle(.secondary)
            } else {
                LabeledContent(title + " · 回执覆盖", value: "未知").font(.caption).foregroundStyle(.orange)
            }
            if current, let warning = client.downloadHistoryWarning { Text(warning).font(.caption2).foregroundStyle(.orange) }
        }
    }
}
