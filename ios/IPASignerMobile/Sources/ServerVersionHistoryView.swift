import SwiftUI
import UserNotifications

@MainActor struct ServerVersionHistoryView: View {
    let app: ServerLibraryItem
    @ObservedObject var client: MobileAPIClient
    @ObservedObject var vault: DocumentVault
    let sourceEpoch: UUID
    private var currentSession: Bool { sourceEpoch == client.signingSessionEpoch && client.catalog != nil }
    @ObservedObject private var installer = LocalDeviceInstaller.shared
    @State private var history: ServerVersionHistory?
    @State private var jobs: [ServerVersionJob] = []
    @State private var cursor: String?
    @State private var consumedCursors: Set<String> = []
    @State private var pagingInterrupted = false
    @State private var message: String?
    @State private var busy = false
    @State private var notifications = false
    @State private var newerOnly = false
    @State private var query = ""
    @State private var statusFilter = ""
    @State private var receiptFilter = ServerDownloadTaskSummary.Filter.all
    @State private var batchKind = ServerArtifactKind.original
    @State private var batchSelected = Set<String>()
    @State private var downloadSelection: ServerDownloadSelection?
    @State private var downloadIndex: [String: ServerDownloadTaskSummary]?
    @State private var localReceipts: [ServerVersionArtifactKey: LocalFileDeletionApproval] = [:]
    @State private var resolvedOriginals: [String: ServerLibraryItem] = [:]
    @State private var originalMessages: [String: String] = [:]
    private func receiptKey(_ kind: ServerArtifactKind, _ id: String) -> ServerVersionArtifactKey {
        .init(kind: kind.rawValue, recordID: id, epoch: sourceEpoch)
    }
    private var downloadedReferences: [LocalDownloadedFileReference] {
        localReceipts.compactMap { key, receipt -> LocalDownloadedFileReference? in
            guard key.epoch == sourceEpoch, let kind = ServerArtifactKind(rawValue: key.kind) else { return nil }
            return .init(id: kind.rawValue + ":" + key.recordID, approval: receipt, classification: kind.vaultClassification)
        }.sorted { $0.id < $1.id }
    }
    private func localFile(_ kind: ServerArtifactKind, _ id: String) -> (VaultFile, LocalFileDeletionApproval)? {
        let key = receiptKey(kind, id)
        guard currentSession, let receipt = localReceipts[key],
              let ref = downloadedReferences.first(where: { $0.id == kind.rawValue + ":" + id }),
              let file = vault.downloadedFile(ref, in: downloadedReferences) else { return nil }
        return (file, receipt)
    }
    @ViewBuilder private func localActions(_ kind: ServerArtifactKind, id: String) -> some View {
        if let (file, receipt) = localFile(kind, id) {
            Text(file.name).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            NavigationLink { ArchiveDetailView(file: file, vault: vault, client: client, expectedFile: receipt) } label: {
                SignerActionLabel(title: "打开本机文件详情", icon: "ActionFolder")
            }.disabled(busy)
            ShareLink(item: file.url) { SignerActionLabel(title: "导出本机副本", systemImage: "square.and.arrow.up") }.disabled(busy)
        } else if localReceipts[receiptKey(kind, id)] != nil {
            Text("本机副本已变化、移除或归类改变；请重新取回指定记录。") .font(.caption).foregroundStyle(.orange)
        }
    }
    private var visibleJobs: [ServerVersionJob] {
        let keys = loadedArtifactKeys
        return (newerOnly ? newerJobs : jobs).filter { RecordSearch.matchesStatus($0.status, selected: statusFilter) &&
            RecordSearch.matches(query, fields: [$0.id, $0.app_id, $0.bundle_id, $0.version, $0.source_version, $0.build ?? "", $0.status]) &&
            receiptFilter.matches(ServerDownloadTaskSummary.signed(id: $0.id, loadedKeys: keys, index: downloadIndex)) }
    }
    private func visibleSources(_ history: ServerVersionHistory) -> [ServerVersionSource] {
        let keys = loadedArtifactKeys
        return history.sources.filter { RecordSearch.matches(query, fields: [$0.id, $0.title, $0.bundle_id, $0.version]) &&
            receiptFilter.matches(ServerDownloadTaskSummary.artifact(kind: "original", id: $0.id, loadedKeys: keys, index: downloadIndex)) }
    }
    private var visibleArtifactKeys: Set<String>? {
        guard let history, let loaded = loadedArtifactKeys,
              let original = ServerDownloadArtifactCoverage.keys(kind: "original", ids: visibleSources(history).map(\.id)),
              let signed = ServerDownloadArtifactCoverage.keys(kind: "signed", ids: visibleJobs.map(\.id)),
              original.union(signed).isSubset(of: loaded) else { return nil }
        return original.union(signed)
    }
    private var loadedArtifactKeys: Set<String>? {
        guard currentSession, let history,
              let originals = ServerDownloadArtifactCoverage.keys(kind: "original", ids: history.sources.map(\.id)),
              let signed = ServerDownloadArtifactCoverage.keys(kind: "signed", ids: jobs.map(\.id)) else { return nil }
        return originals.union(signed)
    }
    private var historicalArtifactKeys: Set<String> { loadedArtifactKeys ?? [] }
    private var batchItems: [ServerLibraryItem] {
        guard let history else { return [] }
        if batchKind == .original {
            let eligible = Set(ServerVersionDownloadPolicy.eligibleOriginals(history.sources).map(\.id))
            return visibleSources(history).filter { eligible.contains($0.id) }.map {
                ServerLibraryItem(id: $0.id, title: $0.title, bundle_id: $0.bundle_id, version: $0.version, created_at: $0.created_at)
            }
        }
        let eligible = Set(ServerVersionDownloadPolicy.eligibleSigned(jobs).map(\.id))
        return visibleJobs.filter { eligible.contains($0.id) }.map {
            ServerLibraryItem(id: $0.id, title: app.title, bundle_id: $0.bundle_id, version: $0.version, created_at: $0.created_at)
        }
    }
    private var batchEligibleIDs: Set<String> { Set(batchItems.map(\.id)) }
    private func toggleBatch(_ id: String) {
        guard !busy, currentSession, batchEligibleIDs.contains(id) else { return }
        if batchSelected.contains(id) { batchSelected.remove(id) }
        else if batchSelected.count < ServerBatchSigningPolicy.limit { batchSelected.insert(id) }
    }
    private func prepareBatch() {
        guard currentSession, scope == client.signingSessionEpoch, phase == .active, !busy,
              let ids = ServerVersionDownloadPolicy.approvedIDs(loaded: batchItems.map(\.id), selected: batchSelected) else { return }
        let chosen = batchItems.filter { ids.contains($0.id) }
        downloadSelection = ServerDownloadSelection(items: chosen, kind: batchKind, epoch: sourceEpoch)
    }
    private var batchSection: some View {
        Section("批量下载 · 已加载版本") {
            Picker("下载类别", selection: Binding(get: { batchKind }, set: { value in
                if value != batchKind { batchSelected.removeAll(); batchKind = value }
            })) {
                Text("原始 IPA").tag(ServerArtifactKind.original)
                Text("签名 IPA").tag(ServerArtifactKind.signed)
            }.disabled(busy)
            LabeledContent("已选 / 可选", value: "\(batchSelected.count) / \(batchItems.count)")
            if let history {
                let visibleCount = batchKind == .original ? visibleSources(history).count : visibleJobs.count
                LabeledContent("当前不可选", value: String(max(0, visibleCount - batchItems.count)))
            }
            if !batchSelected.isEmpty {
                DisclosureGroup("本次选择审核 · \(batchSelected.count) 项") {
                    ForEach(batchItems.filter { batchSelected.contains($0.id) }) { item in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.title + " · v" + item.version).font(.subheadline)
                            Text(item.bundle_id + " · " + item.id).font(.caption2.monospaced()).textSelection(.enabled)
                        }
                    }
                    Text("审核列表不启动下载；继续后仍须明确确认及核对文件摘要。") .font(.caption2).foregroundStyle(.secondary)
                }
            }
            Button(signerTitle: "选择当前筛选结果（最多 \(ServerBatchSigningPolicy.limit) 项）") {
                batchSelected = BatchWorkspacePolicy.addingVisible(batchItems.map(\.id), to: batchSelected, limit: ServerBatchSigningPolicy.limit)
            }.disabled(busy || batchItems.isEmpty || batchSelected.count >= ServerBatchSigningPolicy.limit)
            if !batchSelected.isEmpty { Button("清除选择") { batchSelected.removeAll() }.disabled(busy) }
            Button { prepareBatch() } label: {
                SignerActionLabel(title: "审核并下载 \(batchSelected.count) 项", systemImage: "arrow.down.to.line")
            }.buttonStyle(.borderedProminent).disabled(busy || phase != .active || batchSelected.isEmpty || !batchSelected.isSubset(of: batchEligibleIDs))
            Text("仅选择当前已加载且筛选匹配的同类记录。签名 IPA 批量下载要求服务器明确报告产物存在；实际下载仍独立核对摘要。") .font(.caption).foregroundStyle(.secondary)
            if !downloadedReferences.isEmpty {
                NavigationLink {
                    ServerDownloadedFilesView(references: downloadedReferences, client: client, vault: vault, epoch: sourceEpoch)
                } label: { SignerActionLabel(title: "查看本次版本库已入库文件", icon: "ActionFolder") }.disabled(busy)
            }
        }
    }
    @State private var scope: UUID?
    @Environment(\.scenePhase) private var phase
    private var evidence: DeviceVersionEvidence {
        let targets = Set([app.bundle_id] + jobs.filter { $0.status == "succeeded" }.map(\.bundle_id))
        return .init(snapshot:installer.catalog,selected:installer.selected,identities:targets)
    }
    private var newerJobs: [ServerVersionJob] { jobs.filter { $0.status == "succeeded" && $0.artifact_available == true && evidence.hasNewerVersion(identity:$0.bundle_id,version:$0.version,build:$0.build) } }
    var body: some View {
        List {
            if currentSession {
                overviewSection
                deviceSection
                operationsSection
                if let warning = client.downloadHistoryWarning { Text(warning).font(.caption).foregroundStyle(.orange) }
                if let history {
                    batchSection
                    sourceSection(history)
                    jobSection(history)
                }
            } else { Text("服务器会话已切换，请返回应用库。") }
        }.navigationTitle("应用版本与签名记录").searchable(text: $query, prompt: "版本、Build、Bundle ID、记录 ID")
        .task { await load(reset:true) }
        .refreshable { vault.refresh(); reloadDownloadIndex(); await load(reset:true) }
        .onAppear { vault.refresh(); reloadDownloadIndex() }
        .onChange(of: client.downloadHistoryRevision) { _ in reloadDownloadIndex() }
        .sheet(item: $downloadSelection, onDismiss: { batchSelected.removeAll(); vault.refresh() }) { selection in
            ServerBatchDownloadView(selection: selection, client: client, vault: vault, onSaved: { id, receipt in
                guard currentSession, selection.epoch == sourceEpoch,
                      selection.items.contains(where: { $0.id == id }) else { return }
                localReceipts[receiptKey(selection.kind, id)] = receipt
            })
        }
        .onChange(of: batchEligibleIDs) { ids in batchSelected.formIntersection(ids) }
        .onChange(of: phase) { value in if value != .active { batchSelected.removeAll(); downloadIndex = nil } }
        .onChange(of:client.signingSessionEpoch) { _ in history = nil; jobs = []; cursor = nil; consumedCursors = []; pagingInterrupted = false; notifications = false; newerOnly = false; message = nil; query = ""; statusFilter = ""; receiptFilter = .all; localReceipts = [:]; resolvedOriginals = [:]; originalMessages = [:]; batchSelected.removeAll(); downloadIndex = nil }
        .onChange(of:newerOnly) { value in if value { statusFilter = "" } }
        .onChange(of:phase) { value in if value == .active { reloadDownloadIndex(); Task { await load(reset:true) } } }
    }
    private var overviewSection: some View {
        Section {
            VStack(alignment:.leading,spacing:12) {
                SignerSettingsRow(title:app.title,symbol:"square.stack.3d.up",subtitle:app.bundle_id)
                HStack(spacing:10) {
                    SignerMetric(title:"原始版本记录",value:history.map { String($0.sources.count) + ($0.sources_truncated ? "+" : "") } ?? "—")
                    SignerMetric(title:"已加载成功任务",value:String(jobs.filter { $0.status == "succeeded" }.count))
                }
            }.padding(12).signerHero().listRowBackground(Color.clear)
        }
    }
    private var deviceSection: some View {
        Section("已安装版本 · 配对设备") {
            Text(evidence.summary).font(.subheadline)
            if let date = evidence.observedAt { Text("快照时间："+date.formatted(date:.abbreviated,time:.shortened)).font(.caption).foregroundStyle(.secondary) }
            NavigationLink("读取配对设备应用清单") { LocalDeviceAppsView(vault:vault) }
            if !newerJobs.isEmpty { Label("有 \(newerJobs.count) 个较新的签名产物（已加载记录）",systemImage:"arrow.up.circle.fill").foregroundStyle(Color.accentColor).font(.subheadline) }
            Text("更新提示要求当前配对设备 24 小时内的快照及仍存在的签名产物，不代表授权有效或自动更新。") .font(.caption).foregroundStyle(.secondary)
            Text("仅按精确 Bundle ID 对照已加载签名记录中的目标身份；历史快照不是实时安装证明。") .font(.caption).foregroundStyle(.secondary)
        }
    }
    private var operationsSection: some View {
        Section("版本记录") {
            Picker("下载回执筛选", selection: $receiptFilter) {
                ForEach(ServerDownloadTaskSummary.Filter.allCases) { value in Text(value.label).tag(value) }
            }.disabled(busy)
            receiptCoverage("全部已加载", keys: loadedArtifactKeys)
            receiptCoverage("当前筛选", keys: visibleArtifactKeys)
            Text("回执状态与签名任务状态独立；无回执不等于失败或未开始。覆盖仅指本机日志与当前已加载记录，不代表完整服务器历史或文件仍存在。") .font(.caption2).foregroundStyle(.secondary)
            if receiptFilter != .all { Button("清除回执筛选") { receiptFilter = .all }.disabled(busy) }
            if let visible = visibleArtifactKeys, !visible.isEmpty, visible != loadedArtifactKeys {
                NavigationLink { ServerDownloadHistoryView(client: client, vault: vault, epoch: sourceEpoch, artifactKeys: visible) } label: {
                    SignerSettingsRow(title: "当前筛选版本的下载历史", symbol: "tray.full", subtitle: "仅当前可见的精确类别和记录 ID")
                }.disabled(busy || !currentSession)
                NavigationLink { ServerDownloadHistoryView(client: client, vault: vault, epoch: sourceEpoch, artifactKeys: visible, initialReview: true) } label: {
                    SignerSettingsRow(title: "当前筛选版本的下载异常", symbol: "exclamationmark.circle", color: .orange, subtitle: "仅当前可见记录")
                }.disabled(busy || !currentSession)
            }
            if let visible = visibleArtifactKeys, !visible.isEmpty {
                NavigationLink { ServerDownloadHistoryView(client: client, vault: vault, epoch: sourceEpoch, artifactKeys: visible, initialReview: true, initialBatchReview: true) } label: {
                    SignerSettingsRow(title: "当前版本的待核对批次", symbol: "square.stack.3d.up", subtitle: "仅当前可见身份 · 覆盖缺口与异常分开")
                }.disabled(busy || !currentSession)
            }
            if let history {
                if pagingInterrupted {
                    Text("刷新或签名分页未完成；保留已加载范围，不代表历史完整。") .font(.caption).foregroundStyle(.orange)
                } else if cursor != nil {
                    Text("签名记录仍有未加载页。") .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("本次签名分页已无下一页；不代表服务器全部历史。") .font(.caption).foregroundStyle(.secondary)
                }
                if history.sources_truncated { Text("原始版本仅返回最近一部分；其余记录未计入覆盖。") .font(.caption).foregroundStyle(.secondary) }
            }
            NavigationLink { ServerDownloadHistoryView(client: client, vault: vault, epoch: sourceEpoch, artifactKeys: historicalArtifactKeys) } label: {
                SignerSettingsRow(title: "此版本库的下载历史", symbol: "tray.full", subtitle: "跨会话保留 · 核对原记录后打开")
            }.disabled(busy || !currentSession || historicalArtifactKeys.isEmpty)
            NavigationLink { ServerDownloadHistoryView(client: client, vault: vault, epoch: sourceEpoch, artifactKeys: historicalArtifactKeys, initialReview: true) } label: {
                SignerSettingsRow(title: "此版本库的下载异常", symbol: "exclamationmark.circle", color: .orange, subtitle: "仅已加载版本记录 · 最新回执")
            }.disabled(busy || !currentSession || historicalArtifactKeys.isEmpty)
            Button(signerTitle: "刷新版本与任务") { Task { await load(reset:true) } }.disabled(busy || !currentSession)
            Button(signerTitle: notifications ? "本页完成通知已启用" : "启用本页完成通知") { Task { await enableNotices() } }.disabled(notifications || busy || !currentSession)
            Text("本页前台刷新发现任务完成时提醒；后台通知使用独立服务端配置。") .font(.caption)
            if busy { ProgressView("正在处理…") }
            if let message { Text(message).font(.caption) }
        }
    }
    @ViewBuilder private func receiptCoverage(_ title: String, keys: Set<String>?) -> some View {
        if let result = ServerDownloadTaskSummary.coverage(keys: keys, loadedKeys: loadedArtifactKeys, index: downloadIndex) {
            LabeledContent(title + " · 有回执", value: "\(result.withReceipts) / \(result.loaded)")
            LabeledContent(title + " · 无回执 / 待核对", value: "\(result.withoutReceipts) / \(result.reviewArtifacts)")
        } else {
            LabeledContent(title + " · 回执覆盖", value: "未知").foregroundStyle(.orange)
        }
    }
    private func reloadDownloadIndex() {
        guard currentSession, phase == .active else { downloadIndex = nil; return }
        downloadIndex = ServerDownloadTaskSummary.index(records: try? client.downloadRecords(expectedEpoch: sourceEpoch))
    }
    @ViewBuilder private func receiptSummary(_ receipt: ServerDownloadTaskSummary?) -> some View {
        if let receipt {
            Text(receipt.attempts == 0 ? "本机无已读下载回执" : "历史下载 \(receipt.attempts) 次 · 曾保存 \(receipt.savedAttempts) 次 · 需核对 \(receipt.reviewAttempts) 条")
                .font(.caption).foregroundStyle(.secondary)
            if receipt.attempts > 0 { Text(receipt.reviewDetail).font(.caption2).foregroundStyle(.secondary) }
            if let date = receipt.latestAt {
                Text("最近尝试：" + date.formatted(date: .abbreviated, time: .shortened)).font(.caption2).foregroundStyle(.secondary)
            }
        } else { Text("下载回执范围未确认或不可读取").font(.caption).foregroundStyle(.orange) }
    }
    @ViewBuilder private func reviewLinks(_ receipt: ServerDownloadTaskSummary?, key: String) -> some View {
        if let receipt, phase == .active, currentSession {
            if receipt.batchReviewAttempts > 0 {
                NavigationLink { ServerDownloadHistoryView(client: client, vault: vault, epoch: sourceEpoch, artifactKeys: [key], initialDisposition: .latestReview) } label: {
                    SignerActionLabel(title: "批次最新待核对", systemImage: "square.stack.3d.up")
                }.disabled(busy)
            }
            if receipt.independentReviewAttempts > 0 {
                NavigationLink { ServerDownloadHistoryView(client: client, vault: vault, epoch: sourceEpoch, artifactKeys: [key], initialDisposition: .independentReview) } label: {
                    SignerActionLabel(title: "独立尝试待核对", systemImage: "exclamationmark.circle")
                }.disabled(busy)
            }
        }
    }
    private func sourceSection(_ history:ServerVersionHistory) -> some View {
        let loadedKeys = loadedArtifactKeys
        return Section("原始版本") {
            if visibleSources(history).isEmpty { Text("当前已加载原始记录无匹配").font(.caption).foregroundStyle(.secondary) }
            ForEach(visibleSources(history)) { source in
                VStack(alignment:.leading,spacing:7) {
                    if batchKind == .original && batchEligibleIDs.contains(source.id) {
                        Button { toggleBatch(source.id) } label: {
                            Label(batchSelected.contains(source.id) ? "已选此原始版本" : "选择此原始版本", systemImage: batchSelected.contains(source.id) ? "checkmark.circle.fill" : "circle")
                        }.buttonStyle(.borderless).disabled(busy || (!batchSelected.contains(source.id) && batchSelected.count >= ServerBatchSigningPolicy.limit))
                    } else if batchKind == .original, let reason = ServerVersionDownloadPolicy.originalExclusion(id: source.id, occurrences: history.sources.filter({ $0.id == source.id }).count) {
                        Text("批量不可选：" + reason.label).font(.caption2).foregroundStyle(.secondary)
                    }
                    Text("v"+source.version).font(.headline)
                    Text(source.created_at+" · 原始记录 "+String(source.id.prefix(12))).font(.caption2).foregroundStyle(.secondary)
                    Text(evidence.comparison(identity:source.bundle_id,version:source.version,build:nil)).font(.caption).foregroundStyle(.secondary)
                    Button(signerTitle: "复制原始 IPA 至单机库") { Task { await retrieve(.original,id:source.id) } }.buttonStyle(.borderless).disabled(busy)
                    localActions(.original, id: source.id)
                    if ServerSyncPolicy.validID(source.id), history.sources.filter({ $0.id == source.id }).count == 1 {
                        let receipt = ServerDownloadTaskSummary.artifact(kind: "original", id: source.id, loadedKeys: loadedKeys, index: downloadIndex)
                        receiptSummary(receipt)
                        reviewLinks(receipt, key: "original:" + source.id)
                        NavigationLink {
                            ServerDownloadHistoryView(client: client, vault: vault, epoch: sourceEpoch, artifactKeys: ["original:" + source.id])
                        } label: { SignerActionLabel(title: "此原始版本的下载回执", systemImage: "tray.full") }.disabled(busy)
                        if let receipt, receipt.reviewAttempts > 0 {
                            NavigationLink {
                                ServerDownloadHistoryView(client: client, vault: vault, epoch: sourceEpoch, artifactKeys: ["original:" + source.id], initialReview: true)
                            } label: { SignerActionLabel(title: "此原始版本的历史异常", systemImage: "exclamationmark.circle") }.disabled(busy)
                        }
                    }
                    NavigationLink("签名或续签此版本") {
                        ServerArtifactDetail(item:ServerLibraryItem(id:source.id,title:source.title,bundle_id:source.bundle_id,version:source.version),kind:.original,client:client,vault:vault,sourceEpoch:sourceEpoch)
                    }.accessibilityLabel("签名或续签 \(source.title)，版本 \(source.version)，原始记录 \(source.id)")
                    .disabled(busy || scope != client.signingSessionEpoch)
                }.padding(.vertical,4)
            }
            if history.sources_truncated { Text("显示最近 100 个原始记录；其他版本可从服务器全库搜索。") .font(.caption) }
        }
    }
    private func jobSection(_ history:ServerVersionHistory) -> some View {
        let loadedKeys = loadedArtifactKeys
        return Section("签名任务及版本") {
            Toggle("仅显示可见更新候选",isOn:$newerOnly)
            Picker("任务状态", selection: $statusFilter) {
                Text("全部").tag(""); Text("成功").tag("succeeded"); Text("失败").tag("failed")
                Text("排队").tag("queued"); Text("运行中").tag("running"); Text("待审核").tag("pending_review"); Text("已取消").tag("cancelled")
            }.disabled(newerOnly)
            LabeledContent("筛选结果", value: "\(visibleJobs.count) / \(jobs.count)")
            Text(cursor != nil ? "签名历史还有未加载页；回执范围只含当前已加载记录。" : "回执仅限当前已加载记录；分页结束或异常停止都不代表历史完整。") .font(.caption2).foregroundStyle(.secondary)
            Button("清除筛选") { query = ""; statusFilter = ""; newerOnly = false; receiptFilter = .all }
            ForEach(visibleJobs) { job in jobRow(job,history:history,loadedKeys:loadedKeys) }
            if visibleJobs.isEmpty { Text("当前已加载记录无匹配；可以加载更多历史。") .font(.caption).foregroundStyle(.secondary) }
            if cursor != nil { Button(signerTitle: "更多签名历史") { Task { await load(reset:false) } }.disabled(busy) }
        }
    }
    private func jobRow(_ job:ServerVersionJob,history:ServerVersionHistory,loadedKeys:Set<String>?) -> some View {
        VStack(alignment:.leading,spacing:7) {
            if batchKind == .signed && batchEligibleIDs.contains(job.id) {
                Button { toggleBatch(job.id) } label: {
                    Label(batchSelected.contains(job.id) ? "已选此签名版本" : "选择此签名版本", systemImage: batchSelected.contains(job.id) ? "checkmark.circle.fill" : "circle")
                }.buttonStyle(.borderless).disabled(busy || (!batchSelected.contains(job.id) && batchSelected.count >= ServerBatchSigningPolicy.limit))
            } else if batchKind == .signed, let reason = ServerVersionDownloadPolicy.signedExclusion(job, occurrences: jobs.filter({ $0.id == job.id }).count) {
                Text("批量不可选：" + reason.label).font(.caption2).foregroundStyle(.secondary)
            }
            HStack(alignment:.top) {
                Text(job.source_version+" → "+job.version).font(.headline)
                Spacer(minLength:4)
                SigningStatusChip(status:job.status)
            }
            Text(job.bundle_id).font(.caption).foregroundStyle(.secondary)
            Text("Build "+(job.build ?? "未知")+" · "+job.created_at).font(.caption2).foregroundStyle(.secondary)
            Text("任务 "+String(job.id.prefix(12))+" · 原始记录 "+String(job.app_id.prefix(12))).font(.caption2.monospaced()).foregroundStyle(.secondary)
            NavigationLink {
                NativeJobDetailView(summary: JobDetailSummary(id: job.id, title: app.title, bundleId: job.bundle_id,
                    status: job.status, createdAt: job.created_at, finishedAt: job.finished_at),
                    client: client, vault: vault, sourceEpoch: sourceEpoch)
            } label: { SignerActionLabel(title: "查看任务详情", systemImage: "doc.text.magnifyingglass") }
            .disabled(busy || scope != client.signingSessionEpoch)
            if ServerSyncPolicy.validID(job.id), jobs.filter({ $0.id == job.id }).count == 1 {
                let receipt = ServerDownloadTaskSummary.signed(id: job.id, loadedKeys: loadedKeys, index: downloadIndex)
                receiptSummary(receipt)
                reviewLinks(receipt, key: "signed:" + job.id)
                NavigationLink {
                    ServerDownloadHistoryView(client: client, vault: vault, epoch: sourceEpoch, artifactKeys: ["signed:" + job.id])
                } label: { SignerActionLabel(title: "此签名任务的下载回执", systemImage: "tray.full") }.disabled(busy)
                if let receipt, receipt.reviewAttempts > 0 {
                    NavigationLink {
                        ServerDownloadHistoryView(client: client, vault: vault, epoch: sourceEpoch, artifactKeys: ["signed:" + job.id], initialReview: true)
                    } label: { SignerActionLabel(title: "此签名任务的历史异常", systemImage: "exclamationmark.circle") }.disabled(busy)
                }
            }
            if let source = ServerLibraryLookup.exact(job.app_id, in: history.sources) {
                NavigationLink("查看关联原始版本 · v"+source.version) {
                    ServerArtifactDetail(item:ServerLibraryItem(id:source.id,title:source.title,bundle_id:source.bundle_id,version:source.version),kind:.original,client:client,vault:vault,sourceEpoch:sourceEpoch)
                }.disabled(busy || scope != client.signingSessionEpoch)
            } else {
                if let source = resolvedOriginals[job.app_id], source.id == job.app_id {
                    NavigationLink {
                        ServerArtifactDetail(item: source, kind: .original, client: client, vault: vault, sourceEpoch: sourceEpoch)
                    } label: { SignerActionLabel(title: "查看已定位的原始版本", systemImage: "doc.text.magnifyingglass") }.disabled(busy || !currentSession)
                }
                Button(signerTitle: "查找该任务的原始记录") { Task { await resolveOriginal(id: job.app_id) } }.buttonStyle(.borderless).disabled(busy || !currentSession)
                if let notice = originalMessages[job.app_id] { Text(notice).font(.caption).foregroundStyle(.secondary) }
                else { Text("关联原始记录不在当前页；可按原 ID 查询服务器全库。") .font(.caption2).foregroundStyle(.secondary) }
            }
            if job.status == "succeeded" {
                Text(evidence.comparison(identity:job.bundle_id,version:job.version,build:job.build)).font(.caption).foregroundStyle(.secondary)
                if job.artifact_available == false { Text("服务器签名产物已删除、缺失或路径异常；本机已取回副本独立保留。") .font(.caption).foregroundStyle(.secondary) } else {
                HStack(spacing:10) {
                    Button { Task { await retrieve(.signed,id:job.id) } } label: { SignerActionLabel(title: "复制至单机库", systemImage: "arrow.down.to.line") }.buttonStyle(.bordered)
                    ServerInstallButton(client: client, jobID: job.id, title: job.bundle_id,
                        version: "v"+job.version+" · Build "+(job.build ?? "未知"), sourceEpoch: sourceEpoch, blocked: busy)
                }.disabled(busy || scope != client.signingSessionEpoch)
                }
            }
            localActions(.signed, id: job.id)
        }.padding(.vertical,4)
    }
    @MainActor private func enableNotices() async {
        let epoch = client.signingSessionEpoch
        do {
            let granted = try await UNUserNotificationCenter.current().requestAuthorization(options:[.alert,.sound])
            guard currentSession, epoch == client.signingSessionEpoch else { return }
            notifications = granted; if !granted { message = "系统通知未授权。" }
        } catch { if currentSession { message = error.localizedDescription } }
    }
    @MainActor private func load(reset: Bool) async {
        guard currentSession, !busy else { return }
        let requestedCursor = reset ? nil : cursor
        guard reset || requestedCursor != nil else { return }
        busy = true; defer { busy = false }
        let epoch = client.signingSessionEpoch
        if scope != epoch { history = nil; jobs = []; cursor = nil; consumedCursors = []; pagingInterrupted = false; scope = epoch; notifications = false; localReceipts = [:]; resolvedOriginals = [:]; originalMessages = [:] }
        if reset { resolvedOriginals = [:]; originalMessages = [:]; batchSelected.removeAll(); vault.refresh() }
        do {
            let previous = Dictionary(jobs.map { ($0.id,$0.status) }, uniquingKeysWith: { a,_ in a })
            let page = try await client.versionHistory(appID:app.id,after:requestedCursor,expectedEpoch:sourceEpoch)
            guard epoch == client.signingSessionEpoch, currentSession, !Task.isCancelled else { return }
            // Signed targets may be remapped; only original versions share the source Bundle ID.
            guard page.sources.allSatisfy({ $0.bundle_id == app.bundle_id }) else { throw MobileAPIError.invalidResponse }
            if reset {
                let merged = RecordSearch.mergeLatest([], page.jobs)
                let finished = merged.filter { ["succeeded","failed"].contains($0.status) && ["queued","running","pending_review"].contains(previous[$0.id] ?? "") }.count
                history = page; jobs = merged; cursor = page.next_cursor; consumedCursors = []; pagingInterrupted = false; message = nil
                if finished > 0 {
                    message = "有 \(finished) 项签名任务已结束。"
                    if notifications {
                        let content = UNMutableNotificationContent(); content.title = "IPA Signer"; content.body = "有 \(finished) 项签名任务已结束，请查看结果。"; content.sound = .default
                        try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier:UUID().uuidString,content:content,trigger:nil))
                    }
                }
            } else {
                jobs = RecordSearch.mergeLatest(jobs, page.jobs)
                if let requestedCursor { consumedCursors.insert(requestedCursor) }
                if let next = page.next_cursor, consumedCursors.contains(next) {
                    cursor = nil; pagingInterrupted = true; message = "历史分页未继续推进，请刷新后重试。已加载记录仍保留。"
                } else { cursor = page.next_cursor; pagingInterrupted = false; message = nil }
            }
        } catch { if currentSession, !Task.isCancelled { pagingInterrupted = true; message = error.localizedDescription } }
    }
    @MainActor private func retrieve(_ kind:ServerArtifactKind,id:String) async {
        guard !busy,currentSession,scope == client.signingSessionEpoch else { return }; busy = true; defer { busy = false }
        do {
            let file = try await client.retrieveArtifact(kind:kind,id:id,vault:vault)
            guard currentSession, !Task.isCancelled else { return }
            vault.refresh()
            let key = receiptKey(kind, id)
            localReceipts[key] = LocalFileDeletionApproval.capture(file)
            message = "已取回：" + file.lastPathComponent
            if localFile(kind, id) == nil { message = "文件已取回，但当前无法确认本机副本身份；请从文件库核对。" }
        } catch { if currentSession { message = error.localizedDescription } }
    }
    @MainActor private func resolveOriginal(id: String) async {
        guard currentSession, scope == client.signingSessionEpoch, !busy else { return }
        busy = true; defer { busy = false }
        resolvedOriginals[id] = nil; originalMessages[id] = nil
        do {
            let item = try await client.originalLibraryItem(id: id, expectedEpoch: sourceEpoch)
            guard currentSession, !Task.isCancelled else { return }
            guard let item, item.id == id, item.bundle_id == app.bundle_id else { originalMessages[id] = "未找到对应原始记录，不替换为其他版本。"; return }
            resolvedOriginals[id] = item
            switch item.file_state {
            case "AVAILABLE": originalMessages[id] = "原件可用；进入详情重新审核。"
            case "ARCHIVED": originalMessages[id] = "原件已归档；进入详情恢复。"
            case "MISSING": originalMessages[id] = "原件缺失；保留原始记录。"
            case "CONFLICT": originalMessages[id] = "原件状态冲突；请核对。"
            default: originalMessages[id] = "原件状态未知；进入详情查询。"
            }
        } catch { if currentSession, !Task.isCancelled { originalMessages[id] = error.localizedDescription } }
    }
}
