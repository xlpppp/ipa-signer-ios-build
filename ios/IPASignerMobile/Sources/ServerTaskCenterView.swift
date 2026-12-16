import SwiftUI

/// The catalog is a scoped server snapshot, never an installation receipt.
/// Navigation only: the existing batch screens own their approval and mutations.
@MainActor struct ServerTaskCenterView: View {
    @ObservedObject var client: MobileAPIClient
    @ObservedObject var vault: DocumentVault
    @ObservedObject var portal: PortalController
    let sourceEpoch: UUID
    @Environment(\.dynamicTypeSize) private var dynamicType
    @Environment(\.scenePhase) private var phase
    @State private var query = ""
    @State private var filter = WorkspaceJobFilter.all
    @State private var journalRecords: [ServerJobRecord] = []
    @State private var historyFilter = WorkspaceJobFilter.all
    @State private var downloadIndex: [String: ServerDownloadTaskSummary]?
    @State private var receiptFilter = ServerDownloadTaskSummary.Filter.all
    private var unresolved: [ServerJobRecord] { journalRecords.filter(\.unresolved) }
    @State private var journalError: String?
    @State private var checkingID: String?
    @State private var checkMessages: [String: String] = [:]
    @State private var batchSelected: Set<String> = []
    @State private var batchRunning = false
    @State private var stopRequested = false
    @State private var batchTotal = 0
    @State private var batchCompleted = 0
    @State private var batchConfirmed = 0
    @State private var batchNotice: String?
    private var visibleBatchRows: [ServerJobRecord] { visibleUnknown + visibleHistory }
    private var batchBusy: Bool { batchRunning || checkingID != nil }
    private var canStartBatch: Bool {
        current && phase == .active && !batchBusy && !client.hasMutationInProgress && journalError == nil &&
        ServerJobBatchReview.selected(journalRecords, ids: batchSelected) != nil
    }
    private var visibleUnknown: [ServerJobRecord] {
        unresolved.filter { RecordSearch.matches(query, fields: [$0.id, $0.appID, $0.profileID, $0.created.formatted(), "submission_unknown 待核对"]) }
    }
    private var history: [ServerJobRecord] { journalRecords.filter { !$0.unresolved } }
    private var visibleHistory: [ServerJobRecord] {
        history.filter { historyFilter.includes($0.state) && RecordSearch.matches(query, fields: [$0.id, $0.appID, $0.profileID, $0.created.formatted(), $0.state, historyTitle($0), historySummary($0).title]) }
    }
    private func historyTitle(_ record: ServerJobRecord) -> String {
        record.state == "user_abandoned_unknown" ? "人工放弃待核对" : NativeDashboardView.statusTitle(record.state)
    }
    private func historySummary(_ record: ServerJobRecord) -> JobDetailSummary {
        JobDetailSummary(id: record.id, title: client.catalog?.apps.first(where: { $0.id == record.appID })?.title ?? "原始记录 " + record.appID, bundleId: nil, status: record.state, createdAt: nil, finishedAt: nil)
    }
    private var current: Bool { sourceEpoch == client.signingSessionEpoch && client.catalog != nil }
    private var jobs: [MobileJobItem] { current ? (client.catalog?.jobs ?? []) : [] }
    private var loadedArtifactKeys: Set<String>? {
        guard current else { return nil }
        return ServerDownloadArtifactCoverage.keys(kind: "signed", ids: jobs.map(\.id))
    }
    private var visible: [MobileJobItem] {
        let keys = loadedArtifactKeys
        return jobs.filter { filter.includes($0.status) && RecordSearch.matches(query, fields: [$0.title, $0.bundleId, $0.id, $0.appId, $0.profileId, $0.createdAt, $0.status]) &&
            receiptFilter.matches(ServerDownloadTaskSummary.signed(id: $0.id, loadedKeys: keys, index: downloadIndex)) }
    }
    private var visibleArtifactKeys: Set<String>? {
        guard let loaded = loadedArtifactKeys,
              let keys = ServerDownloadArtifactCoverage.keys(kind: "signed", ids: visible.map(\.id)), keys.isSubset(of: loaded) else { return nil }
        return keys
    }
    private func count(_ group: WorkspaceJobFilter) -> String { current ? String(jobs.filter { group.includes($0.status) }.count) : "—" }
    @ViewBuilder private var taskMetrics: some View {
        SignerMetric(title: "执行中 / 排队", value: count(.active))
        SignerMetric(title: "待审核", value: count(.review))
        SignerMetric(title: "失败", value: count(.failed))
        SignerMetric(title: "待核对提交", value: journalError == nil ? String(unresolved.count) : "—")
    }
    private func batchToggle(_ record: ServerJobRecord) -> some View {
        Button {
            if batchSelected.contains(record.id) { batchSelected.remove(record.id) }
            else if batchSelected.count < ServerJobBatchReview.limit { batchSelected.insert(record.id) }
        } label: {
            Image(systemName: batchSelected.contains(record.id) ? "checkmark.circle.fill" : "circle")
                .font(.title3).foregroundStyle(batchSelected.contains(record.id) ? Color.accentColor : Color.secondary)
        }.buttonStyle(.borderless)
            .accessibilityLabel(batchSelected.contains(record.id) ? "取消选择任务 " + record.id : "选择任务 " + record.id)
            .disabled(batchBusy || (!batchSelected.contains(record.id) && batchSelected.count >= ServerJobBatchReview.limit))
    }
    var body: some View {
        List {
            if current {
                Section {
                    VStack(alignment: .leading, spacing: 12) {
                        Label("服务器任务工作台", systemImage: "server.rack").font(.title2.bold())
                        if dynamicType.isAccessibilitySize {
                            VStack(spacing: 8) { taskMetrics }
                        } else {
                            VStack(spacing: 8) {
                                HStack(spacing: 8) {
                                    SignerMetric(title: "执行中 / 排队", value: count(.active))
                                    SignerMetric(title: "待审核", value: count(.review))
                                }
                                HStack(spacing: 8) {
                                    SignerMetric(title: "失败", value: count(.failed))
                                    SignerMetric(title: "待核对提交", value: journalError == nil ? String(unresolved.count) : "—")
                                }
                            }
                        }
                        Text("仅统计当前已同步任务，不代表服务器全部历史或设备安装状态。") .font(.caption).foregroundStyle(.secondary)
                    }.padding(16).signerHero().listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0)).listRowBackground(Color.clear)
                }
                Section("快捷操作") {
                    NavigationLink { ServerDownloadPlansView(client: client, vault: vault, epoch: sourceEpoch) } label: { SignerSettingsRow(title: "已保存下载选择", symbol: "list.bullet.clipboard", subtitle: "未开始项重新核对 · 手动继续") }
                    NavigationLink { ServerDownloadHistoryView(client: client, vault: vault, epoch: sourceEpoch) } label: { SignerSettingsRow(title: "下载与入库历史", symbol: "tray.full", color: .blue, subtitle: "跨会话回执 · 精确核对 · 不自动重试") }
                    NavigationLink { ServerDownloadHistoryView(client: client, vault: vault, epoch: sourceEpoch, initialReview: true) } label: { SignerSettingsRow(title: "最新下载异常", symbol: "exclamationmark.circle", color: .orange, subtitle: "历史异常及未确认回执 · 非实时任务") }
                    NavigationLink { ServerDownloadHistoryView(client: client, vault: vault, epoch: sourceEpoch, initialReview: true, initialBatchReview: true) } label: { SignerSettingsRow(title: "待核对下载批次", symbol: "square.stack.3d.up", subtitle: "历史批次 · 非自动重试队列") }
                    NavigationLink { ServerSyncView(client: client, vault: vault, portal: portal, initialKind: .original, startBatch: true) } label: { SignerSettingsRow(title: "批量服务器签名", symbol: "checkmark.shield", color: .indigo, subtitle: "选择原始 IPA · 审核配置 · 提交") }
                    NavigationLink { ServerSyncView(client: client, vault: vault, portal: portal, initialKind: .signed, startBatch: true) } label: { SignerSettingsRow(title: "批量下载与安装", symbol: "arrow.down.app", color: .blue, subtitle: "选择服务器已签名版本") }
                    NavigationLink { ServerBatchRenewalView(client: client, sourceEpoch: sourceEpoch) } label: { SignerSettingsRow(title: "批量续签计划", symbol: "arrow.triangle.2.circlepath", color: .purple) }
                    NavigationLink { ServerActivityView(client: client, vault: vault, sourceEpoch: sourceEpoch) } label: { SignerSettingsRow(title: "签名活动与完成提醒", symbol: "clock.arrow.circlepath") }
                }
                Section("当前任务下载回执覆盖") {
                    ServerDownloadScopeCoverageView(client: client, epoch: sourceEpoch, artifactKeys: loadedArtifactKeys, loadedKeys: loadedArtifactKeys, index: downloadIndex)
                    ServerDownloadScopeCoverageView(client: client, epoch: sourceEpoch, artifactKeys: visibleArtifactKeys, loadedKeys: loadedArtifactKeys, index: downloadIndex, title: "当前筛选")
                    if let keys = visibleArtifactKeys, !keys.isEmpty, downloadIndex != nil {
                        NavigationLink { ServerDownloadHistoryView(client: client, vault: vault, epoch: sourceEpoch, artifactKeys: keys, initialReview: true) } label: {
                            SignerSettingsRow(title: "当前筛选任务的下载异常", symbol: "exclamationmark.circle", color: .orange, subtitle: "仅当前可见任务身份")
                        }
                    }
                    if let keys = loadedArtifactKeys, !keys.isEmpty {
                        NavigationLink { ServerDownloadHistoryView(client: client, vault: vault, epoch: sourceEpoch, artifactKeys: keys) } label: {
                            SignerSettingsRow(title: "已加载任务的下载历史", symbol: "tray.full", subtitle: "仅当前任务记录 ID · 不受搜索筛选影响")
                        }
                        NavigationLink { ServerDownloadHistoryView(client: client, vault: vault, epoch: sourceEpoch, artifactKeys: keys, initialReview: true) } label: {
                            SignerSettingsRow(title: "已加载任务的下载异常", symbol: "exclamationmark.circle", color: .orange, subtitle: "按原回执核对 · 不自动重试")
                        }
                    }
                }
                Section("批量只读核对") {
                    LabeledContent("已选任务", value: "\(batchSelected.count) / \(ServerJobBatchReview.limit)")
                    if !batchSelected.isEmpty {
                        let hidden = batchSelected.subtracting(Set(visibleBatchRows.map(\.id))).count
                        if hidden > 0 { Text("其中 \(hidden) 项不在当前筛选结果中；开始后仍核对已选任务。").font(.caption).foregroundStyle(.secondary) }
                    }
                    HStack {
                        Button { batchSelected = ServerJobBatchReview.adding(visibleBatchRows, to: batchSelected) } label: { SignerActionLabel(title: "选择当前筛选", systemImage: "checklist") }
                            .buttonStyle(.borderless).disabled(batchBusy || journalError != nil || visibleBatchRows.isEmpty || batchSelected.count >= ServerJobBatchReview.limit)
                        Spacer()
                        Button { batchSelected.removeAll() } label: { SignerActionLabel(title: "清除选择", systemImage: "xmark.circle") }
                            .buttonStyle(.borderless).disabled(batchBusy || batchSelected.isEmpty)
                    }
                    Button { Task { await checkBatch() } } label: { SignerActionLabel(title: "核对已选任务", systemImage: "magnifyingglass.circle") }
                        .disabled(!canStartBatch)
                    if batchTotal > 0 {
                        ProgressView(value: Double(batchCompleted), total: Double(batchTotal))
                        Text("已处理 \(batchCompleted)/\(batchTotal) · 已取得匹配回执 \(batchConfirmed) · 未确认 \(batchCompleted - batchConfirmed) · 未开始 \(batchTotal - batchCompleted)").font(.caption)
                    }
                    if batchRunning {
                        if let checkingID { Text("正在核对：" + checkingID).font(.caption2.monospaced()).foregroundStyle(.secondary) }
                        Button(signerTitle: stopRequested ? "停止后续核对中…" : "停止后续核对") { stopRequested = true }.disabled(stopRequested)
                    }
                    if let batchNotice { Text(batchNotice).font(.caption).foregroundStyle(.secondary) }
                    Text("逐项查询原任务，不提交新任务。查询失败保留原记录；停止只影响尚未开始的项目。").font(.caption).foregroundStyle(.secondary)
                }
                Section("本机待核对提交") {
                    if let journalError { Text(journalError).font(.caption).foregroundStyle(.orange) }
                    else if visibleUnknown.isEmpty { Text(unresolved.isEmpty ? "暂无未确认提交" : "没有符合搜索条件的未确认提交").foregroundStyle(.secondary) }
                    ForEach(visibleUnknown) { record in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(alignment: .firstTextBaseline) {
                                batchToggle(record)
                                Text(historySummary(record).title).font(.headline)
                            }
                            Text(record.id).font(.caption.monospaced()).textSelection(.enabled)
                            Text("提交时间 " + record.created.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                            Button { Task { await check(record) } } label: {
                                SignerActionLabel(title: checkingID == record.id ? "正在核对…" : "只读核对原任务", systemImage: "magnifyingglass")
                            }.disabled(batchBusy || phase != .active || client.hasMutationInProgress)
                            if let message = checkMessages[record.id] { Text(message).font(.caption).foregroundStyle(.secondary) }
                        }.padding(.vertical, 4)
                    }
                    Text("仅查询原任务 ID 并核对原始记录、配置 ID；未查到不代表未提交，不自动重签或解除待核对。") .font(.caption).foregroundStyle(.secondary)
                }
                Section("本机提交历史") {
                    Picker("历史状态", selection: $historyFilter) { ForEach(WorkspaceJobFilter.allCases) { group in Text(group.title).tag(group) } }
                    LabeledContent("匹配记录", value: journalError == nil ? "\(visibleHistory.count) / \(history.count)" : "—")
                    if journalError == nil && visibleHistory.isEmpty { Text("暂无匹配的本机历史记录").foregroundStyle(.secondary) }
                    ForEach(visibleHistory) { record in
                        HStack(alignment: .top, spacing: 10) {
                            batchToggle(record)
                            NavigationLink { NativeJobDetailView(summary: historySummary(record), client: client, vault: vault, sourceEpoch: sourceEpoch, expectedRecord: record) } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                Text(historySummary(record).title).font(.headline)
                                Text(record.id).font(.caption2.monospaced()).foregroundStyle(.secondary)
                                Text("本机记录：" + historyTitle(record)).font(.subheadline)
                                Text("提交时间 " + record.created.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                                if let receiptAt = record.lastReceiptAt { Text("状态记录更新 " + receiptAt.formatted(date: .abbreviated, time: .shortened)).font(.caption2).foregroundStyle(.secondary) }
                                if record.state == "user_abandoned_unknown" { Text("人工放弃不代表服务器未创建任务。").font(.caption2).foregroundStyle(.orange) }
                                if let message = checkMessages[record.id] { Text(message).font(.caption).foregroundStyle(.secondary) }
                            }.padding(.vertical, 4)
                            }.disabled(batchRunning)
                        }
                    }
                    Text("历史状态仅为本机已保存的提交或核对记录；进入详情时重新查询原任务。") .font(.caption).foregroundStyle(.secondary)
                }
                Section("当前任务") {
                    Picker("状态", selection: $filter) { ForEach(WorkspaceJobFilter.allCases) { group in Text(group.title).tag(group) } }
                    Picker("下载回执筛选", selection: $receiptFilter) { ForEach(ServerDownloadTaskSummary.Filter.allCases) { value in Text(value.label).tag(value) } }
                    LabeledContent("匹配任务", value: "\(visible.count) / \(jobs.count)")
                    if filter != .all || historyFilter != .all || receiptFilter != .all || !query.isEmpty {
                        Button { query = ""; filter = .all; historyFilter = .all; receiptFilter = .all } label: { SignerActionLabel(title: "清除筛选", systemImage: "xmark.circle") }
                    }
                    if visible.isEmpty { Text("暂无匹配任务").foregroundStyle(.secondary) }
                    ForEach(visible) { job in
                        VStack(alignment: .leading, spacing: 6) {
                        NavigationLink { NativeJobDetailView(job: job, client: client, vault: vault, sourceEpoch: sourceEpoch) } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(job.title).font(.headline)
                                Text(job.bundleId).font(.caption).foregroundStyle(.secondary)
                                Text(job.createdAt).font(.caption2).foregroundStyle(.secondary)
                                SigningStatusChip(status: job.status)
                            }.padding(.vertical, 4)
                        }
                        if ServerSyncPolicy.validID(job.id), jobs.filter({ $0.id == job.id }).count == 1 {
                            if let receipt = ServerDownloadTaskSummary.signed(id: job.id, loadedKeys: loadedArtifactKeys, index: downloadIndex) {
                                Text(receipt.attempts == 0 ? "本机无已读下载回执" : "历史下载 \(receipt.attempts) 次 · 曾保存 \(receipt.savedAttempts) 次 · 需核对 \(receipt.reviewAttempts) 条")
                                    .font(.caption).foregroundStyle(.secondary)
                                if receipt.attempts > 0 { Text(receipt.reviewDetail).font(.caption2).foregroundStyle(.secondary) }
                                if let date = receipt.latestAt {
                                    Text("最近尝试：" + date.formatted(date: .abbreviated, time: .shortened)).font(.caption2).foregroundStyle(.secondary)
                                }
                            } else {
                                Text("下载回执范围未确认或不可读取").font(.caption).foregroundStyle(.orange)
                            }
                            NavigationLink {
                                ServerDownloadHistoryView(client: client, vault: vault, epoch: sourceEpoch, artifactKeys: ["signed:" + job.id])
                            } label: { SignerActionLabel(title: "此任务的下载回执", systemImage: "tray.full") }.disabled(phase != .active)
                            if let receipt = ServerDownloadTaskSummary.signed(id: job.id, loadedKeys: loadedArtifactKeys, index: downloadIndex), receipt.reviewAttempts > 0 {
                                if receipt.batchReviewAttempts > 0 {
                                    NavigationLink { ServerDownloadHistoryView(client: client, vault: vault, epoch: sourceEpoch, artifactKeys: ["signed:" + job.id], initialDisposition: .latestReview) } label: {
                                        SignerActionLabel(title: "批次最新待核对", systemImage: "square.stack.3d.up")
                                    }.disabled(phase != .active)
                                }
                                if receipt.independentReviewAttempts > 0 {
                                    NavigationLink { ServerDownloadHistoryView(client: client, vault: vault, epoch: sourceEpoch, artifactKeys: ["signed:" + job.id], initialDisposition: .independentReview) } label: {
                                        SignerActionLabel(title: "独立尝试待核对", systemImage: "exclamationmark.circle")
                                    }.disabled(phase != .active)
                                }
                                NavigationLink {
                                    ServerDownloadHistoryView(client: client, vault: vault, epoch: sourceEpoch, artifactKeys: ["signed:" + job.id], initialReview: true)
                                } label: { SignerActionLabel(title: "此任务的历史异常", systemImage: "exclamationmark.circle") }.disabled(phase != .active)
                            }
                        }
                        }
                    }
                }
                if client.isLoading { ProgressView("正在同步服务器数据…") }
                if let error = client.errorMessage { Text(error).foregroundStyle(.secondary).font(.caption) }
            } else {
                Label("会话已切换或未登录，请返回后重新进入。", systemImage: "person.crop.circle.badge.exclamationmark").foregroundStyle(.secondary)
            }
        }.listStyle(.insetGrouped).navigationTitle("任务工作台")
            .searchable(text: $query, prompt: "搜索任务、应用、配置 ID 或日期")
            .refreshable { if current { await client.refresh(); reloadUnknown(); reloadDownloadIndex() } }
            .toolbar { ToolbarItem(placement: .navigationBarTrailing) { Button { Task { if current { await client.refresh(); reloadUnknown(); reloadDownloadIndex() } } } label: { SignerActionLabel(title: "刷新", systemImage: "arrow.clockwise") }.disabled(!current || client.isLoading) } }
            .onAppear { reloadUnknown(); reloadDownloadIndex() }
            .onChange(of: client.downloadHistoryRevision) { _ in reloadDownloadIndex() }
            .onChange(of: client.jobJournalRevision) { _ in reloadUnknown() }
            .onChange(of: client.signingSessionEpoch) { _ in
                stopRequested = true; batchSelected.removeAll(); batchTotal = 0; batchCompleted = 0; batchConfirmed = 0; batchNotice = nil
                query = ""; filter = .all; historyFilter = .all; receiptFilter = .all; journalRecords = []; checkMessages = [:]; journalError = nil; downloadIndex = nil
            }
            .onChange(of: phase) { value in
                if value == .active { reloadDownloadIndex() } else { stopRequested = true; downloadIndex = nil }
            }
            .onDisappear { stopRequested = true }
    }
    private func reloadDownloadIndex() {
        guard current, phase == .active else { downloadIndex = nil; return }
        downloadIndex = ServerDownloadTaskSummary.index(records: try? client.downloadRecords(expectedEpoch: sourceEpoch))
    }
    private func reloadUnknown() {
        guard current else { journalRecords = []; return }
        do { journalRecords = try client.serverJobRecords(expectedEpoch: sourceEpoch); journalError = nil }
        catch { journalRecords = []; journalError = error.localizedDescription }
    }
    private func checkBatch() async {
        guard canStartBatch else { return }
        let approved: [ServerJobRecord]
        do {
            let live = try client.serverJobRecords(expectedEpoch: sourceEpoch)
            guard let displayed = ServerJobBatchReview.selected(journalRecords, ids: batchSelected),
                  let selected = ServerJobBatchReview.selected(live, ids: batchSelected), selected == displayed else {
                batchNotice = "选择中的记录已变化，请刷新后重新选择。"; reloadUnknown(); return
            }
            approved = selected
        } catch { batchNotice = error.localizedDescription; reloadUnknown(); return }
        batchRunning = true; stopRequested = false
        batchTotal = approved.count; batchCompleted = 0; batchConfirmed = 0; batchNotice = nil
        for record in approved { checkMessages[record.id] = nil }
        defer { checkingID = nil; batchRunning = false; reloadUnknown() }
        for record in approved {
            guard current, phase == .active, !stopRequested, !Task.isCancelled, !client.hasMutationInProgress else { break }
            checkingID = record.id
            do {
                // Do not substitute a changed row or a different original request.
                let live = try client.serverJobRecords(expectedEpoch: sourceEpoch)
                guard live.first(where: { $0.id == record.id }) == record else {
                    checkMessages[record.id] = "本机记录已变化，本次未查询。"; batchCompleted += 1; continue
                }
                let detail = try await client.recoverJob(record, expectedEpoch: sourceEpoch)
                guard current, !Task.isCancelled else { break }
                checkMessages[record.id] = "已核对：" + NativeDashboardView.statusTitle(detail.status)
                batchConfirmed += 1; batchSelected.remove(record.id)
            } catch {
                guard current, !Task.isCancelled else { break }
                checkMessages[record.id] = "未取得匹配回执，保留原记录：" + error.localizedDescription
            }
            batchCompleted += 1
        }
        if current { batchNotice = batchCompleted == batchTotal ? "本次核对结束；未确认项目仍保留选择。" : "已停止后续核对，未开始项目仍保留选择。" }
    }
    private func check(_ record: ServerJobRecord) async {
        guard current, phase == .active, !batchBusy, unresolved.contains(record) else { return }
        checkingID = record.id; defer { checkingID = nil; reloadUnknown() }
        checkMessages[record.id] = nil
        do {
            _ = try await client.recoverJob(record, expectedEpoch: sourceEpoch)
            guard current, !Task.isCancelled else { return }
        } catch {
            guard current, !Task.isCancelled else { return }
            checkMessages[record.id] = "仍待核对：" + error.localizedDescription
        }
    }
}


/// Persisted intent is separate from history; authenticated lookup must succeed
/// before any fresh transfer can be offered. No metadata or credentials on disk.
@MainActor private struct ServerDownloadPlansView: View {
    @ObservedObject var client: MobileAPIClient
    @ObservedObject var vault: DocumentVault
    let epoch: UUID
    @Environment(\.scenePhase) private var phase
    @State private var plans: [ServerDownloadPlan]?
    @State private var chosen: ServerDownloadPlan?
    @State private var items: [ServerLibraryItem] = []
    @State private var selection: ServerDownloadSelection?
    @State private var selectedIDs: Set<String> = []
    @State private var observedIDs: Set<String> = []
    @State private var discardConfirmation = false
    @State private var busy = false
    @State private var message: String?
    @State private var generation = UUID()
    private var current: Bool { epoch == client.signingSessionEpoch && client.catalog != nil && phase == .active }
    private var selectedItems: [ServerLibraryItem] {
        guard let chosen, let ids = chosen.orderedRecoverySelection(selectedIDs, available: items.map(\.id)) else { return [] }
        return ids.compactMap { id in items.first(where: { $0.id == id }) }
    }
    var body: some View {
        List {
            if current {
                Section("本机保存的选择") {
                    Text("仅保存当前服务器的记录身份和尝试标记；不是执行队列。已开始项须核对历史。") .font(.caption).foregroundStyle(.secondary)
                    if let plans {
                        if plans.isEmpty { Text("没有已保存的选择。") }
                        ForEach(plans) { plan in
                            Button { Task { await review(plan) } } label: {
                                VStack(alignment: .leading) {
                                    Text(plan.created.formatted())
                                    Text("\(ServerArtifactKind(rawValue: plan.kind)?.label ?? plan.kind) · 原选 \(plan.ids.count) · 未标记尝试 \(plan.unstarted.count)").font(.caption)
                                }
                            }.disabled(busy)
                        }
                    } else { Text("选择计划不可读取。") }
                }
                if let chosen {
                    Section("重新核对结果") {
                        Text("当前授权可见且无尝试证据：\(items.count) / \(chosen.ids.count)。缺失项保持原记录。") .font(.caption)
                        ForEach(chosen.ids, id: \.self) { id in
                            if let item = items.first(where: { $0.id == id }) {
                                Toggle("原位置 \(chosen.context(id)?.position ?? 0) · " + item.title + " · " + item.version,
                                       isOn: Binding(get: { selectedIDs.contains(id) }, set: { enabled in
                                    if enabled { selectedIDs.insert(id) } else { selectedIDs.remove(id) }
                                })).disabled(busy)
                            } else {
                                let status = observedIDs.contains(id) ? "已有原批次回执" : (chosen.attempted.contains(id) ? "已标记尝试，须核对历史" : "当前授权不可见或原件不可用")
                                Text("原位置 \(chosen.context(id)?.position ?? 0) · " + status)
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            if let slot = chosen.context(id), slot.valid, observedIDs.contains(id) {
                                NavigationLink("核对该原位置回执") {
                                    ServerDownloadHistoryView(client: client, vault: vault, epoch: epoch,
                                        artifactKeys: [chosen.kind + ":" + id], batchID: chosen.id, batchSlot: slot)
                                }
                            }
                        }
                        LabeledContent("恢复选择", value: "\(selectedItems.count) / \(items.count)")
                        Button("全选可恢复项") { selectedIDs = Set(items.map(\.id)) }.disabled(busy || items.isEmpty)
                        Button("清除选择") { selectedIDs = [] }.disabled(busy || selectedIDs.isEmpty)
                        if let kind = ServerArtifactKind(rawValue: chosen.kind), !selectedItems.isEmpty {
                            Button("审核并继续这些未开始项") { selection = .init(id: chosen.id, items: selectedItems, kind: kind, epoch: epoch, recoveredPlan: chosen) }.disabled(busy)
                        }
                        if chosen.attempted.isEmpty {
                            Button("撤销未开始的保存计划", role: .destructive) { discardConfirmation = true }.disabled(busy)
                            Text("仅撤销从未尝试且无原批次回执的选择意图，不删除下载历史或文件。") .font(.caption).foregroundStyle(.secondary)
                        }
                        NavigationLink("核对原批次下载历史") { ServerDownloadHistoryView(client: client, vault: vault, epoch: epoch, batchID: chosen.id) }
                    }
                }
                if let message { Text(message).font(.caption).foregroundStyle(.secondary) }
            } else { Text("会话不可用，请重新进入。") }
        }.navigationTitle("已保存下载选择")
            .onAppear { reload() }.refreshable { reload() }
            .onChange(of: phase) { value in if value == .active { reload() } else { clear() } }
            .onChange(of: client.signingSessionEpoch) { _ in clear() }
            .confirmationDialog("撤销未开始的保存计划？", isPresented: $discardConfirmation, titleVisibility: .visible) {
                Button("撤销保存计划", role: .destructive) { discardChosen() }
                Button("取消", role: .cancel) {}
            }
            .sheet(item: $selection, onDismiss: { reload() }) { value in ServerBatchDownloadView(selection: value, client: client, vault: vault) }
    }
    private func clear() { generation = UUID(); plans = nil; chosen = nil; items = []; selectedIDs = []; observedIDs = []; discardConfirmation = false; selection = nil; message = nil; busy = false }
    private func reload() { clear(); if current { plans = try? client.downloadPlans(expectedEpoch: epoch) } }
    private func discardChosen() {
        guard current, !busy, let chosen else { return }
        do { try client.discardUnusedDownloadPlan(chosen, expectedEpoch: epoch); reload(); message = "已撤销未开始的选择计划。" }
        catch { message = error.localizedDescription }
    }
    private func review(_ plan: ServerDownloadPlan) async {
        guard current, !busy else { return }
        generation = UUID(); let request = generation; busy = true; chosen = nil; items = []; selectedIDs = []; observedIDs = []; discardConfirmation = false; message = nil
        defer { if generation == request { busy = false } }
        do {
            let fresh = try await client.reviewDownloadPlan(plan, expectedEpoch: epoch)
            guard current, generation == request else { return }
            let history = try client.downloadRecords(expectedEpoch: epoch)
            try client.verifyDownloadPlan(plan, expectedEpoch: epoch)
            let recoverable = try plan.recoveryIDs(records: history)
            guard Set(fresh.map(\.id)).isSubset(of: Set(recoverable)) else { throw ServerDownloadPlan.Store.Failure.changed }
            observedIDs = Set(history.filter { $0.batch?.id == plan.id }.map(\.recordID))
            chosen = plan; items = fresh; selectedIDs = Set(fresh.map(\.id))
        } catch { if current, generation == request { message = error.localizedDescription } }
    }
}
