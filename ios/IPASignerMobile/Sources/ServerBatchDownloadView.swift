import SwiftUI

struct ServerDownloadSelection: Identifiable {
    var id = UUID()
    let items: [ServerLibraryItem]
    let kind: ServerArtifactKind
    let epoch: UUID
    var recoveredPlan: ServerDownloadPlan? = nil
}

private enum BatchDownloadStatus: String, Equatable {
    case pending, downloading, saved, failed, notStarted
    var label: String {
        switch self {
        case .pending: return "待下载"
        case .downloading: return "正在下载"
        case .saved: return "已入库"
        case .failed: return "下载失败"
        case .notStarted: return "未开始"
        }
    }
}

private struct BatchDownloadRow: Identifiable {
    var id: String { item.id }
    let item: ServerLibraryItem
    var status = BatchDownloadStatus.pending
    var output: LocalFileDeletionApproval?
    var error: String?
}

@MainActor
struct ServerBatchDownloadView: View {
    let selection: ServerDownloadSelection
    @ObservedObject var client: MobileAPIClient
    @ObservedObject var vault: DocumentVault
    var onSaved: ((String, LocalFileDeletionApproval) -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var rows: [BatchDownloadRow] = []
    @State private var durablePlan: ServerDownloadPlan?
    @State private var running = false
    @State private var hasRun = false
    @State private var stopRequested = false
    @State private var message: String?
    @State private var query = ""
    @State private var resultFilter = "all"
    private var visibleRows: [BatchDownloadRow] {
        rows.filter { BatchWorkspacePolicy.matchesDownloadFilter($0.status.rawValue, filter: resultFilter) &&
            RecordSearch.matches(query, fields: [$0.item.title, $0.item.bundle_id, $0.item.version, $0.id, $0.status.label]) }
    }
    private var visibleRetryIDs: Set<String> {
        Set(visibleRows.filter { BatchWorkspacePolicy.retryableDownload($0.status.rawValue) }.map(\.id))
    }
    private var current: Bool { selection.epoch == client.signingSessionEpoch && client.catalog != nil }
    private var saved: Int { rows.filter { $0.status == .saved }.count }
    private var failed: Int { rows.filter { $0.status == .failed }.count }
    private var retryCount: Int { rows.filter { BatchWorkspacePolicy.retryableDownload($0.status.rawValue) }.count }
    private func reference(_ row: BatchDownloadRow) -> LocalDownloadedFileReference {
        .init(id: selection.kind.rawValue + ":" + row.id, approval: row.output, classification: selection.kind.vaultClassification)
    }
    private var downloadedReferences: [LocalDownloadedFileReference] {
        rows.filter { $0.status == .saved }.map(reference)
    }
    private func currentFile(_ row: BatchDownloadRow) -> VaultFile? {
        guard current, row.status == .saved else { return nil }
        return vault.downloadedFile(reference(row), in: downloadedReferences)
    }
    private var completedFiles: [URL] {
        rows.compactMap { currentFile($0)?.url }
    }

    var body: some View {
        NavigationStack {
            List {
                if current {
                    summarySection
                    Section(selection.kind.label) {
                        Picker("结果", selection: $resultFilter) {
                            Text("全部").tag("all")
                            Text("已入库").tag("saved")
                            Text("未完成").tag("unfinished")
                            Text("等待 / 下载中").tag("pending")
                        }
                        LabeledContent("当前显示", value: "\(visibleRows.count) / \(rows.count)")
                        if visibleRows.isEmpty { Text("没有符合筛选条件的文件。").foregroundStyle(.secondary) }
                        ForEach(visibleRows) { row in downloadRow(row) }
                    }
                    actionSection
                } else { Label("服务器会话已切换，已停止后续下载。", systemImage: "exclamationmark.circle").foregroundStyle(.secondary) }
            }
            .navigationTitle("批量下载")
            .searchable(text: $query, prompt: "应用、版本、记录 ID")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button(signerTitle: running ? "停止后续下载" : "关闭") { if running { stopRequested = true } else { dismiss() } } } }
            .interactiveDismissDisabled(running)
            .onAppear { vault.refresh(); if rows.isEmpty { rows = selection.items.map { BatchDownloadRow(item: $0) }; durablePlan = selection.recoveredPlan } }
            .onDisappear { stopRequested = true }
            .onChange(of: phase) { value in if value != .active { stopRequested = true } else { vault.refresh() } }
            .onChange(of: client.signingSessionEpoch) { _ in stopRequested = true }
        }
    }

    private var summarySection: some View {
        Section {
            VStack(alignment: .leading, spacing: 12) {
                Label("TRANSFER CENTER", systemImage: "arrow.down.to.line").font(.caption.weight(.semibold)).tracking(1)
                Text("下载至单机文件库").font(.title2.bold())
                HStack(spacing: 12) {
                    SignerMetric(title: "已选", value: String(selection.items.count))
                    SignerMetric(title: "已入库", value: String(saved))
                    SignerMetric(title: "失败", value: String(failed))
                }
                ProgressView(value: Double(saved + failed), total: Double(max(rows.count, 1)))
                Text("每个文件独立验证 SHA-256，保留可续传的分段缓存。已入库文件不会因后续下载失败而删除。") .font(.caption).foregroundStyle(.secondary)
            }.padding(14).signerHero().listRowBackground(Color.clear)
            if let message { Text(message).font(.footnote).foregroundStyle(.secondary) }
            if let warning = client.downloadHistoryWarning { Text(warning).font(.caption).foregroundStyle(.orange) }
        }
    }

    private func downloadRow(_ row: BatchDownloadRow) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(row.item.title).font(.headline)
            Text(row.item.bundle_id + " · v" + row.item.version).font(.caption).foregroundStyle(.secondary)
            if !row.item.fileSummary.isEmpty { Text(row.item.fileSummary).font(.caption2).foregroundStyle(.secondary) }
            Label(row.status.label, systemImage: row.status == .saved ? "checkmark.circle.fill" : "arrow.down.circle")
                .font(.caption.weight(.medium)).foregroundStyle(row.status == .saved ? Color.green : Color.secondary)
            if row.status == .downloading, let fraction = client.transferFraction(kind: selection.kind, id: row.id) {
                ProgressView(value: fraction)
            }
            if let error = row.error { Text(error).font(.caption).foregroundStyle(.orange) }
            if !running, current, ServerSyncPolicy.validID(row.id), rows.filter({ $0.id == row.id }).count == 1 {
                NavigationLink {
                    if selection.kind == .signed {
                        NativeJobDetailView(summary: JobDetailSummary(id: row.id, title: row.item.title,
                            bundleId: row.item.bundle_id, status: "未同步", createdAt: row.item.created_at, finishedAt: nil),
                            client: client, vault: vault, sourceEpoch: selection.epoch)
                    } else {
                        ServerArtifactDetail(item: row.item, kind: selection.kind, client: client, vault: vault, sourceEpoch: selection.epoch)
                    }
                } label: {
                    Label(selection.kind == .signed ? "查看原签名任务" : "查看服务器原记录", systemImage: "doc.text.magnifyingglass")
                }
                if let slot = batchContext(for: row.id) {
                    if slot.valid {
                        NavigationLink {
                            ServerDownloadHistoryView(client: client, vault: vault, epoch: selection.epoch,
                                artifactKeys: [selection.kind.rawValue + ":" + row.id], batchID: selection.id, batchSlot: slot)
                        } label: { Label("此选择项下载历史", systemImage: "clock.arrow.circlepath") }
                    }
                }
            }
            if hasRun, !running, current, BatchWorkspacePolicy.retryableDownload(row.status.rawValue) {
                Button { Task { await download(retry: true, only: [row.id]) } } label: {
                    Label("仅继续此文件", systemImage: "arrow.clockwise")
                }.buttonStyle(.borderless).disabled(phase != .active)
            }
            if let file = currentFile(row) {
                Text(file.name).font(.caption2).foregroundStyle(.secondary).textSelection(.enabled)
                NavigationLink { ArchiveDetailView(file: file, vault: vault, client: client, expectedFile: row.output) } label: {
                    Label("本机文件详情", systemImage: "doc.text.magnifyingglass")
                }.disabled(running)
                ShareLink(item: file.url) { Label("导出 IPA", systemImage: "square.and.arrow.up") }.disabled(running)
            } else if row.status == .saved {
                if let receipt = row.output { Text(receipt.url.lastPathComponent).font(.caption2).foregroundStyle(.secondary) }
                Text("入库记录保留，但文件已变化、移除或无法核对。可返回应用库重新下载。")
                    .font(.caption).foregroundStyle(.orange)
            }
        }.padding(.vertical, 4)
    }

    private var actionSection: some View {
        Section {
            if !hasRun {
                if durablePlan == nil {
                    Button("保存选择，稍后下载") {
                        do { try preparePlan(); message = "已保存选择，未开始下载。" } catch { message = error.localizedDescription }
                    }.disabled(rows.isEmpty || running || !current || phase != .active)
                }
                Button { Task { await download() } } label: { SignerActionLabel(title: "下载 \(rows.count) 个文件", systemImage: "arrow.down.to.line").frame(maxWidth: .infinity) }
                    .buttonStyle(.borderedProminent).disabled(rows.isEmpty || running || !current || phase != .active)
            }
            if running {
                Button(signerTitle: "停止后续下载", role: .destructive) { stopRequested = true }.disabled(stopRequested)
                if stopRequested { Text("当前文件结束后停止。") .font(.caption).foregroundStyle(.secondary) }
            } else if hasRun {
                NavigationLink {
                    ServerDownloadHistoryView(client: client, vault: vault, epoch: selection.epoch, batchID: selection.id)
                } label: { SignerActionLabel(title: "本批次持久化下载回执", systemImage: "clock.arrow.circlepath") }
                if !downloadedReferences.isEmpty {
                    NavigationLink {
                        ServerDownloadedFilesView(references: downloadedReferences, client: client, vault: vault, epoch: selection.epoch)
                    } label: { SignerActionLabel(title: "查看本次入库文件（\(completedFiles.count)/\(saved) 可用）", icon: "ActionFolder") }
                }
                if !completedFiles.isEmpty { ShareLink(items: completedFiles) { Label("导出已完成的 \(completedFiles.count) 个文件", systemImage: "square.and.arrow.up") } }
                if !visibleRetryIDs.isEmpty && visibleRetryIDs.count < retryCount {
                    Button { let ids = visibleRetryIDs; Task { await download(retry: true, only: ids) } } label: {
                        SignerActionLabel(title: "继续当前筛选的 \(visibleRetryIDs.count) 项", systemImage: "arrow.clockwise")
                    }.disabled(!current || running || phase != .active)
                }
                if retryCount > 0 {
                    Button { Task { await download(retry: true) } } label: {
                        SignerActionLabel(title: "继续下载 \(retryCount) 个未完成文件", systemImage: "arrow.clockwise")
                    }.disabled(!current || running || phase != .active)
                }
                Button(signerTitle: "完成，返回应用库") { dismiss() }
                Text("可逐项继续，也可继续全部未完成文件；已入库文件不会重复下载。切换到后台时，当前文件结束后停止后续下载。") .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func batchContext(for rowID: String) -> ServerDownloadRecord.BatchContext? {
        if let plan = durablePlan { return plan.context(rowID) }
        guard selection.recoveredPlan == nil, let position = selection.items.firstIndex(where: { $0.id == rowID }),
              selection.items.filter({ $0.id == rowID }).count == 1 else { return nil }
        return .init(id: selection.id, position: position + 1, selectedCount: selection.items.count)
    }
    private func preparePlan() throws {
        if let plan = durablePlan { try client.verifyDownloadPlan(plan, expectedEpoch: selection.epoch); return }
        let plan = ServerDownloadPlan(id: selection.id, kind: selection.kind.rawValue, ids: rows.map(\.id), created: Date())
        try client.saveDownloadPlan(plan, expectedEpoch: selection.epoch)
        durablePlan = plan
    }
    @MainActor private func download(retry: Bool = false, only: Set<String>? = nil) async {
        guard current, phase == .active, !running, retry == hasRun, ServerBatchSigningPolicy.validSelection(rows.map(\.id)) else { return }
        let indices = BatchWorkspacePolicy.downloadIndices(ids: rows.map(\.id), states: rows.map { $0.status.rawValue }, retry: retry, only: only)
        guard !indices.isEmpty else { return }
        var persistenceWarning: String?
        if durablePlan != nil || !hasRun {
            do { try preparePlan() } catch {
                // Preserve the existing manually approved download when the new
                // optional draft store is unavailable, but never resume a saved plan without it.
                guard durablePlan == nil, selection.recoveredPlan == nil else { message = error.localizedDescription; return }
                persistenceWarning = "选择计划无法保存；仅本次手动下载，未开始项不可恢复。"
            }
        } else { persistenceWarning = "本次未保存选择计划；未开始项不可恢复。" }
        if let recovered = selection.recoveredPlan, !hasRun {
            do {
                guard Set(rows.map(\.id)).isSubset(of: Set(try recovered.recoveryIDs(records: client.downloadRecords(expectedEpoch: selection.epoch)))) else { throw ServerDownloadPlan.Store.Failure.changed }
            } catch { message = error.localizedDescription; return }
        }
        running = true; hasRun = true; stopRequested = false; message = persistenceWarning
        defer { running = false }
        for i in indices { rows[i].status = .pending; rows[i].error = nil; rows[i].output = nil }
        for i in indices {
            guard current, phase == .active, !stopRequested, !Task.isCancelled else { break }
            let id = rows[i].id
            guard let context = batchContext(for: id) else { message = "选择计划身份已变化。"; break }
            if let plan = durablePlan {
                do {
                    if plan.attempted.contains(id) {
                        guard retry else { throw ServerDownloadPlan.Store.Failure.changed }
                        try client.verifyDownloadPlan(plan, expectedEpoch: selection.epoch)
                    } else { durablePlan = try client.markDownloadPlan(plan, id: id, expectedEpoch: selection.epoch) }
                } catch { message = error.localizedDescription; break }
            }
            rows[i].status = .downloading
            do {
                let url = try await client.retrieveArtifact(kind: selection.kind, id: id, vault: vault, batch: context)
                guard current else { return }
                vault.refresh()
                rows[i].output = LocalFileDeletionApproval.capture(url); rows[i].status = .saved
                if let receipt = rows[i].output, currentFile(rows[i]) != nil { onSaved?(id, receipt) }
            } catch {
                guard current else { return }
                rows[i].status = .failed; rows[i].error = error.localizedDescription
                if Task.isCancelled { break }
                if case .needsLogin? = error as? MobileAPIError { break }
                if case .invalidServer? = error as? MobileAPIError { break }
                // Independent read-only downloads may continue; no mutation is replayed.
            }
        }
        guard current else { return }
        for i in rows.indices where rows[i].status == .pending { rows[i].status = .notStarted }
        let summary = "已入库 \(saved) 项，失败 \(failed) 项，未开始 \(rows.count - saved - failed) 项。"
        message = [message, summary].compactMap { $0 }.joined(separator: " ")
    }
}

/// Same exact receipt scope can be reached from a transfer or version library.
/// The view never discovers extra files by name or automatically uploads,
/// installs, signs or retries. A missing receipt remains a visible history row.
@MainActor
struct ServerDownloadedFilesView: View {
    let references: [LocalDownloadedFileReference]
    @ObservedObject var client: MobileAPIClient
    @ObservedObject var vault: DocumentVault
    let epoch: UUID
    @Environment(\.scenePhase) private var phase
    @State private var query = ""
    @State private var availableOnly = false
    private var current: Bool { epoch == client.signingSessionEpoch && client.catalog != nil }
    private func file(_ ref: LocalDownloadedFileReference) -> VaultFile? {
        guard current else { return nil }
        return vault.downloadedFile(ref, in: references)
    }
    private var available: [URL] { references.compactMap { file($0)?.url } }
    var body: some View {
        List {
            if current {
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        Label("LOCAL DOWNLOADS", systemImage: "folder.fill").font(.caption.weight(.semibold)).tracking(1)
                        Text("已入库文件").font(.title2.bold())
                        HStack(spacing: 16) {
                            SignerMetric(title: "历史记录", value: String(references.count))
                            SignerMetric(title: "当前可用", value: String(available.count))
                            SignerMetric(title: "不可用", value: String(references.count - available.count))
                        }
                        Text("仅展示来源工作台的已入库记录；不包含同名替换文件或其他本机文件。") .font(.caption).foregroundStyle(.secondary)
                    }.padding(14).signerHero().listRowBackground(Color.clear)
                    Toggle("仅显示当前可用文件", isOn: $availableOnly)
                    if !available.isEmpty {
                        ShareLink(items: available) { Label("导出全部可用的 \(available.count) 个文件", systemImage: "square.and.arrow.up") }
                    }
                }
                Section("原入库记录") {
                    ForEach(Array(references.enumerated()), id: \.offset) { entry in
                        let ref = entry.element
                        let local = file(ref)
                        if (!availableOnly || local != nil) && RecordSearch.matches(query, fields: [ref.approval?.url.lastPathComponent ?? "", ref.id, ServerSyncPolicy.classificationLabel(ref.classification)]) {
                            VStack(alignment: .leading, spacing: 5) {
                                Text(ref.approval?.url.lastPathComponent ?? "未记录本机文件").font(.subheadline.weight(.medium))
                                Text(ServerSyncPolicy.classificationLabel(ref.classification)).font(.caption).foregroundStyle(.secondary)
                                if let local, let receipt = ref.approval {
                                    Text(ByteCountFormatter.string(fromByteCount: local.size, countStyle: .file)).font(.caption2).foregroundStyle(.secondary)
                                    NavigationLink {
                                        ArchiveDetailView(file: local, vault: vault, client: client, expectedFile: receipt)
                                    } label: { SignerActionLabel(title: "查看本机文件详情", icon: "ActionFolder") }
                                } else {
                                    Label("原文件不可核对，保留入库历史", systemImage: "exclamationmark.circle").font(.caption).foregroundStyle(.orange)
                                }
                            }.padding(.vertical, 4)
                        }
                    }
                }
            } else { Text("服务器会话已切换，请返回来源工作台。") }
        }
        .navigationTitle("入库文件库")
        .searchable(text: $query, prompt: "文件名称、记录 ID 或分类")
        .onAppear { vault.refresh() }
        .refreshable { vault.refresh() }
        .onChange(of: phase) { value in if value == .active { vault.refresh() } }
    }
}
