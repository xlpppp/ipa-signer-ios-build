import SwiftUI

/// Consistent status presentation across dashboard, activity and version history.
struct SigningStatusChip: View {
    let status: String
    private var symbol: String {
        switch status {
        case "succeeded": return "checkmark.circle.fill"
        case "failed": return "xmark.circle.fill"
        case "running": return "arrow.triangle.2.circlepath"
        case "queued": return "clock"
        case "pending_review": return "exclamationmark.shield"
        default: return "circle.dotted"
        }
    }
    var body: some View {
        Label(NativeDashboardView.statusTitle(status), systemImage: symbol)
            .font(.caption.weight(.semibold))
            .foregroundStyle(NativeDashboardView.statusColor(status))
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(NativeDashboardView.statusColor(status).opacity(0.12), in: Capsule())
            .accessibilityElement(children: .combine)
    }
}

/// Read-only context for historical records that are no longer in the recent catalog.
struct JobDetailSummary {
    let id: String
    let title: String
    let bundleId: String?
    let status: String
    let createdAt: String?
    let finishedAt: String?

    init(id: String, title: String, bundleId: String?, status: String, createdAt: String?, finishedAt: String?) {
        self.id = id; self.title = title; self.bundleId = bundleId
        self.status = status; self.createdAt = createdAt; self.finishedAt = finishedAt
    }
    init(_ job: MobileJobItem) {
        self.init(id: job.id, title: job.title, bundleId: job.bundleId, status: job.status,
                  createdAt: job.createdAt, finishedAt: job.finishedAt)
    }
}

struct NativeJobDetailView: View {
    let job: JobDetailSummary
    @ObservedObject var client: MobileAPIClient
    @ObservedObject var vault: DocumentVault
    let sourceEpoch: UUID
    let expectedRecord: ServerJobRecord?
    init(job: MobileJobItem, client: MobileAPIClient, vault: DocumentVault, sourceEpoch: UUID) {
        self.init(summary: JobDetailSummary(job), client: client, vault: vault, sourceEpoch: sourceEpoch)
    }

    init(summary: JobDetailSummary, client: MobileAPIClient, vault: DocumentVault, sourceEpoch: UUID, expectedRecord: ServerJobRecord? = nil) {
        self.job = summary; self.client = client; self.vault = vault; self.sourceEpoch = sourceEpoch; self.expectedRecord = expectedRecord
    }

    @State private var retrieval: String?
    @State private var retrieving = false
    @State private var downloadedFile: LocalFileDeletionApproval?
    private var downloadedVaultFile: VaultFile? {
        guard current, let receipt = downloadedFile, receipt.unchanged else { return nil }
        return vault.files.first(where: { $0.url == receipt.url })
    }
    @State private var detail: MobileJobDetail?
    @State private var loading = false
    @State private var error: String?
    @Environment(\.scenePhase) private var phase
    @State private var autoRefresh = true
    @State private var confirmCancel = false
    @State private var cancelling = false
    @State private var recoveryOriginal: ServerLibraryItem?
    @State private var recoveryMessage: String?
    @State private var resolvingOriginal = false
    private func canRecover(_ detail: MobileJobDetail) -> Bool {
        ["failed", "cancelled", "interrupted"].contains(detail.status) || (detail.status == "succeeded" && !detail.artifactPresent)
    }
    private var pollingKey: String { "\(phase)-\(autoRefresh)-\(client.signingSessionEpoch)-\(current)" }
    private var current: Bool { sourceEpoch == client.signingSessionEpoch && client.catalog != nil }

    var body: some View {
        List {
            if !current { Text("服务器会话已切换或过期，请返回应用库重新选择任务。") } else {
            Section {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Image(systemName: "checkmark.shield").font(.title2.weight(.medium))
                            .padding(12).background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                        Spacer()
                        Text("SIGNING TASK").font(.caption2.weight(.semibold)).tracking(1.5)
                    }
                    Text(job.title).font(.title2.weight(.bold))
                    if let bundleId = job.bundleId { Text(bundleId).font(.footnote).foregroundStyle(.secondary).textSelection(.enabled) }
                    Label(NativeDashboardView.statusTitle(current ? (detail?.status ?? job.status) : "未同步"), systemImage: "circle.fill")
                        .font(.subheadline.weight(.medium))
                }
                .foregroundStyle(.primary).padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
                .signerHero()
                .listRowInsets(EdgeInsets(top:8,leading:0,bottom:8,trailing:0)).listRowBackground(Color.clear)
            }
            Section("任务信息") {
                HStack { Text("状态"); Spacer(); SigningStatusChip(status:current ? (detail?.status ?? job.status) : "未同步") }
                LabeledContent("任务 ID", value: String(job.id.prefix(16)))
                LabeledContent("创建时间", value: detail?.createdAt ?? job.createdAt ?? "尚未读取")
                if let finished = detail?.finishedAt ?? job.finishedAt {
                    LabeledContent("结束时间", value: finished)
                }
                if expectedRecord != nil, detail == nil { Text("本机历史摘要；须取得对应服务器回执后才能操作。").font(.caption).foregroundStyle(.secondary) }
                Toggle("前台自动刷新", isOn: $autoRefresh)
                if loading { ProgressView("正在读取服务器任务状态…") }
                if let error { Text(error).font(.footnote).foregroundStyle(.orange); Text("本次未取得任务状态；上方为历史摘要，操作已暂停。").font(.caption).foregroundStyle(.secondary) }
            }
            if current, let detail {
                Section("签名结果") {
                    if detail.status == "failed" {
                        LabeledContent("错误码", value: detail.failureCode ?? "SIGNING_FAILED")
                        Text(SigningErrorAdvisor.advice(for: detail.failureCode).title).font(.subheadline.bold())
                        Text(SigningErrorAdvisor.advice(for: detail.failureCode).nextAction)
                            .font(.footnote)
                        Text("为保护签名材料，手机端只展示脱敏错误码及参考动作；完整诊断请在私有管理台查看。")
                            .font(.caption).foregroundStyle(.secondary)
                    } else if detail.status == "cancelled" {
                        Text("排队任务已取消，未执行签名。") .font(.footnote)
                    } else if detail.status == "succeeded" {
                        Text(detail.artifactPresent ? "服务器签名输出文件存在（不等于设备安装成功）" : "服务器记录为成功，但未找到预期输出文件。")
                            .font(.footnote)
                    } else {
                        Text("任务尚未完成；请刷新后再次查询。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
            if current, let detail {
                if detail.status == "queued" {
                    Section("任务操作") {
                        Button(role: .destructive) { confirmCancel = true } label: { SignerActionLabel(title: "取消排队任务", icon: "ActionClose") }.disabled(cancelling || loading)
                        Text("已开始签名的任务不能强制取消。") .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if canRecover(detail) {
                    Section("原始文件与重新签名") {
                        Button { Task { await resolveOriginal() } } label: {
                            SignerActionLabel(title: resolvingOriginal ? "正在定位原始版本…" : "定位原始 IPA", icon: "ActionSearch")
                        }.disabled(resolvingOriginal || loading || cancelling)
                        if resolvingOriginal { ProgressView() }
                        if let original = recoveryOriginal, original.id == detail.appId {
                            LabeledContent("原始版本", value: original.title + " · v" + original.version)
                            LabeledContent("文件状态", value: OriginalFileState.label(original.file_state ?? "UNKNOWN"))
                            if ["AVAILABLE", "ARCHIVED"].contains(original.file_state ?? "") {
                                NavigationLink {
                                    ServerArtifactDetail(item: original, kind: .original, client: client, vault: vault, sourceEpoch: sourceEpoch)
                                } label: { SignerActionLabel(title: original.file_state == "ARCHIVED" ? "查看并恢复归档原件" : "重新审核并签名", icon: "ActionRefresh") }
                            }
                        }
                        if let recoveryMessage { Text(recoveryMessage).font(.caption).foregroundStyle(.secondary) }
                        Text("按原始记录 ID 查询服务器全库，不选择同名版本。签名仍需重新审核当前授权，不重放旧参数。") .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            if current, detail?.installPath != nil,
               detail?.status == "succeeded", detail?.artifactPresent == true {
                Section("分发") {
                    ServerInstallButton(client: client, jobID: job.id, title: job.title,
                        version: nil, sourceEpoch: sourceEpoch, blocked: retrieving)
                    Text("仍需由 iOS 验证证书、描述文件、设备资格和实际安装结果。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if current, detail?.status == "succeeded", detail?.artifactPresent == true {
                Section("签名 IPA") {
                    Button { Task {
                        guard current, !retrieving else { return }
                        let started = client.signingSessionEpoch
                        retrieving = true; defer { retrieving = false }
                        do {
                            let url = try await client.retrieveArtifact(kind: .signed, id: job.id, vault: vault)
                            guard current, started == client.signingSessionEpoch else { return }
                            vault.refresh(); downloadedFile = LocalFileDeletionApproval.capture(url)
                            retrieval = "已取回：" + url.lastPathComponent
                        } catch { if started == client.signingSessionEpoch { retrieval = error.localizedDescription } }
                    } } label: { SignerActionLabel(title: retrieving ? "正在下载…" : "复制 IPA 至单机库", systemImage: "arrow.down.to.line") }.buttonStyle(.bordered).disabled(retrieving)
                    if let retrieval { Text(retrieval).font(.caption) }
                    if let local = downloadedVaultFile {
                        NavigationLink { ArchiveDetailView(file: local, vault: vault, client: client, expectedFile: downloadedFile) } label: { SignerActionLabel(title: "打开本机文件详情", icon: "ActionFolder") }
                        ShareLink(item: local.url) { Label("导出 IPA", systemImage: "square.and.arrow.up") }
                    } else if downloadedFile != nil {
                        Text("原下载文件已移除或发生变化，请重新下载核对。") .font(.caption).foregroundStyle(.orange)
                    }
                }
            }
            Section {
                Button(signerTitle: "刷新任务详情") { Task { await refresh() } }.disabled(loading)
            }
            }
        }
        .navigationTitle("任务详情")
        .confirmationDialog("取消此排队任务？", isPresented: $confirmCancel, titleVisibility: .visible) {
            Button("确认取消任务", role: .destructive) { Task { await cancelJob() } }
        }
        .task(id: pollingKey) { await observeJob() }
        .refreshable { await refresh() }
        .onChange(of: client.signingSessionEpoch) { _ in detail = nil; retrieval = nil; downloadedFile = nil; error = nil; confirmCancel = false; recoveryOriginal = nil; recoveryMessage = nil }
    }

    @MainActor private func resolveOriginal() async {
        guard current, !resolvingOriginal, !loading, !cancelling, let selected = detail, canRecover(selected) else { return }
        resolvingOriginal = true; recoveryOriginal = nil; recoveryMessage = nil
        defer { resolvingOriginal = false }
        do {
            let item = try await client.originalLibraryItem(id: selected.appId, expectedEpoch: sourceEpoch)
            guard current, !Task.isCancelled, let latest = detail, latest.appId == selected.appId, canRecover(latest) else { return }
            recoveryOriginal = item
            switch item?.file_state {
            case "AVAILABLE": recoveryMessage = "已定位此任务的原始版本，可重新审核。"
            case "ARCHIVED": recoveryMessage = "原件已归档，请先在原始文件管理中恢复。"
            case "MISSING": recoveryMessage = "服务器原件缺失；请先恢复对应原始文件，不会改用其他版本。"
            case "CONFLICT": recoveryMessage = "原始文件状态冲突，请管理员核对。"
            default: recoveryMessage = item == nil ? "原始记录已不存在或当前不可查询。" : "原始文件状态未知，请先核对。"
            }
        } catch {
            guard current, !Task.isCancelled else { return }
            recoveryMessage = error.localizedDescription
        }
    }

    @MainActor private func cancelJob() async {
        guard current, !cancelling, !loading, detail?.status == "queued" else { return }
        cancelling = true; defer { cancelling = false }
        do {
            let result = try await client.cancelQueuedJob(id: job.id, expectedEpoch: sourceEpoch)
            guard current else { return }
            if let expectedRecord, !expectedRecord.acceptsReceipt(id: result.id, appID: result.appId, profileID: result.profileId, status: result.status) { detail = nil; throw MobileAPIError.invalidResponse }
            detail = result; error = nil
        } catch {
            guard current else { return }
            cancelling = false; await refresh()
            self.error = error.localizedDescription + "；请核对最新任务状态。"
        }
    }

    @MainActor private func observeJob() async {
        guard current, phase == .active else { return }
        let start = client.signingSessionEpoch
        await refresh()
        while autoRefresh && phase == .active && !Task.isCancelled && start == client.signingSessionEpoch && current {
            guard error == nil, let status = detail?.status, ["queued", "running", "pending_review"].contains(status) else { return }
            do { try await Task.sleep(nanoseconds: 5_000_000_000) } catch { return }
            guard !Task.isCancelled, phase == .active, autoRefresh, start == client.signingSessionEpoch else { return }
            await refresh()
        }
    }

    @MainActor private func refresh() async {
        guard current, !loading, !cancelling, !resolvingOriginal else { return }
        recoveryOriginal = nil; recoveryMessage = nil
        let started = sourceEpoch
        loading = true
        defer { loading = false }
        do {
            let value: MobileJobDetail
            if let expectedRecord { value = try await client.refreshTrackedJob(expectedRecord, expectedEpoch: sourceEpoch) }
            else { value = try await client.fetchJobDetail(jobID: job.id, expectedEpoch: sourceEpoch) }
            guard current, started == client.signingSessionEpoch, !Task.isCancelled else { return }
            detail = value; error = nil
        } catch { if started == client.signingSessionEpoch, !Task.isCancelled { detail = nil; confirmCancel = false; self.error = error.localizedDescription } }
    }
}
