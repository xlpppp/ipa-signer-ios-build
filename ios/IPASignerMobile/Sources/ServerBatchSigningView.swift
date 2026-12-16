import SwiftUI

struct ServerBatchSelection: Identifiable {
    let id = UUID()
    let items: [ServerLibraryItem]
    let epoch: UUID
}

private struct ServerBatchReviewRow: Identifiable {
    var id: String { item.id }
    let item: ServerLibraryItem
    var expectation: ServerBatchExpectation?
    var plan: ServerSigningPlan?
    var profiles: [ServerProfileSummary] = []
    var profileID = ""
    var state = ServerBatchItemState.reviewing
    var detail = "等待服务器检查"
    var jobID: String?
    var included = true
    var canSubmit: Bool {
        included && state == .ready && expectation != nil && profiles.contains { $0.id == profileID }
    }
}

@MainActor
struct ServerBatchSigningView: View {
    let selection: ServerBatchSelection
    @ObservedObject var client: MobileAPIClient
    @ObservedObject var vault: DocumentVault
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var rows: [ServerBatchReviewRow] = []
    @State private var preparing = false
    @State private var running = false
    @State private var hasRun = false
    @State private var stopRequested = false
    @State private var confirm = false
    @State private var message: String?
    @State private var commonProfileID = ""
    private var manualRows: [ServerBatchReviewRow] {
        rows.filter { $0.included && $0.state == .ready && $0.expectation?.isSimpleManual == true && !$0.profiles.isEmpty }
    }
    private var commonProfiles: [ServerProfileSummary] {
        let eligible = manualRows
        let ids = BatchWorkspacePolicy.commonProfiles(eligible.map { $0.profiles.map(\.id) })
        return (eligible.first?.profiles ?? []).filter { ids.contains($0.id) }
    }
    private var current: Bool { selection.epoch == client.signingSessionEpoch && client.catalog != nil }
    private var readyCount: Int { rows.filter(\.canSubmit).count }
    private var queuedCount: Int { rows.filter { $0.state == .queued }.count }
    private var unknownCount: Int { rows.filter { $0.state == .unknown }.count }

    var body: some View {
        NavigationStack {
            List {
                if current {
                    summarySection
                    if !preparing && !hasRun && !commonProfiles.isEmpty { commonProfileSection }
                    ForEach($rows) { $row in rowSection($row) }
                    actionSection
                } else {
                    Label("服务器会话已切换，本批操作已停止。请返回重新选择。", systemImage: "exclamationmark.circle")
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("批量签名")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button(signerTitle: running ? "停止后续提交" : "关闭") { if running { stopRequested = true } else { dismiss() } } } }
            .interactiveDismissDisabled(running)
            .confirmationDialog("仅提交已审核的 \(readyCount) 项？", isPresented: $confirm, titleVisibility: .visible) {
                Button("确认提交") { Task { await execute() } }
            } message: { Text("普通 IPA 保留原始 Bundle ID，不启用插件或删除选项；专用 IPA 使用服务器预设。未选择配置及不符合批量条件的项不会提交。入队不等于签名成功。") }
            .task { await prepare() }
            .onChange(of: client.signingSessionEpoch) { _ in stopRequested = true; confirm = false }
            .onDisappear { stopRequested = true; confirm = false }
            .onChange(of: phase) { value in if value != .active { if running { stopRequested = true }; confirm = false } }
        }
    }

    private var summarySection: some View {
        Section {
            VStack(alignment: .leading, spacing: 12) {
                Label("BATCH SIGNING", systemImage: "square.stack.3d.up").font(.caption.weight(.semibold)).tracking(1)
                Text(hasRun ? "提交结果" : "签名前审核").font(.title2.bold())
                HStack(spacing: 12) {
                    metric("已选", selection.items.count)
                    metric(hasRun ? "已入队" : "可提交", hasRun ? queuedCount : readyCount)
                    metric(hasRun ? "待核对" : "未就绪", hasRun ? unknownCount : selection.items.count - readyCount)
                }
                Text("服务器最终检查证书、描述文件、组件和授权。每项独立记录，异常时不自动重试。")
                    .font(.caption).foregroundStyle(.secondary)
            }.padding(14).signerHero()
            .listRowBackground(Color.clear)
            if preparing { ProgressView("读取签名计划…") }
            if running { ProgressView(stopRequested ? "等待当前请求结束…" : "正在提交任务…") }
            if let message { Text(message).font(.footnote).foregroundStyle(.secondary) }
        }
    }

    private func metric(_ title: String, _ value: Int) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(String(value)).font(.title2.weight(.semibold)).monospacedDigit()
            Text(title).font(.caption).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func rowSection(_ row: Binding<ServerBatchReviewRow>) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                Text(row.wrappedValue.item.title).font(.headline)
                Text(row.wrappedValue.item.bundle_id + " · v" + row.wrappedValue.item.version)
                    .font(.caption).foregroundStyle(.secondary)
                Label(!row.wrappedValue.included && row.wrappedValue.state == .ready ? "已排除" : row.wrappedValue.state.label, systemImage: row.wrappedValue.state == .queued ? "checkmark.circle.fill" : "info.circle")
                    .font(.caption.weight(.medium)).foregroundStyle(row.wrappedValue.state == .queued ? Color.green : Color.secondary)
                Text(row.wrappedValue.detail).font(.caption).foregroundStyle(.secondary)
                if let jobID = row.wrappedValue.jobID { Text("任务 " + jobID).font(.caption2.monospaced()).textSelection(.enabled) }
            }
            if let jobID = row.wrappedValue.jobID, row.wrappedValue.state == .queued, !running, current {
                NavigationLink {
                    NativeJobDetailView(summary: JobDetailSummary(id: jobID, title: row.wrappedValue.item.title,
                        bundleId: row.wrappedValue.expectation?.targetBundleID, status: "queued", createdAt: nil, finishedAt: nil),
                        client: client, vault: vault, sourceEpoch: selection.epoch)
                } label: { SignerActionLabel(title: "查看任务 / 取回签名产物", systemImage: "doc.text.magnifyingglass") }
            }
            if row.wrappedValue.state == .ready && !hasRun {
                Toggle("本次提交", isOn: row.included).disabled(preparing || running)
            }
            if !row.wrappedValue.profiles.isEmpty && !hasRun {
                Picker("签名配置", selection: row.profileID) {
                    Text("请选择").tag("")
                    ForEach(row.wrappedValue.profiles) { profile in Text(profile.reviewLabel + " · " + profile.bundle_pattern).tag(profile.id) }
                }.disabled(preparing || running || !row.wrappedValue.included)
                if let p = row.wrappedValue.profiles.first(where: { $0.id == row.wrappedValue.profileID }) {
                    Text(ProfileExpiryLabel.label(p.expiration)).font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var commonProfileSection: some View {
        Section("普通 IPA 批量配置") {
            Picker("共同签名配置", selection: $commonProfileID) {
                Text("请选择").tag("")
                ForEach(commonProfiles) { profile in Text(profile.reviewLabel + " · " + profile.bundle_pattern).tag(profile.id) }
            }
            Button { applyCommonProfile() } label: {
                SignerActionLabel(title: "应用至 \(manualRows.count) 项普通 IPA", systemImage: "checklist")
            }.disabled(!commonProfiles.contains { $0.id == commonProfileID } || running || !current)
            Text("仅应用所有已审核普通 IPA 共同匹配的配置；专用预设保持不变。可以逐项调整，最终仍需确认提交。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func applyCommonProfile() {
        guard current, !preparing, !running, !hasRun,
              commonProfiles.contains(where: { $0.id == commonProfileID }) else { return }
        for i in rows.indices where rows[i].included && rows[i].state == .ready && rows[i].expectation?.isSimpleManual == true {
            if rows[i].profiles.contains(where: { $0.id == commonProfileID }) { rows[i].profileID = commonProfileID }
        }
    }

    private var actionSection: some View {
        Section {
            if !hasRun {
                Button { confirm = true } label: { SignerActionLabel(title: "提交 \(readyCount) 项签名", systemImage: "checkmark.shield").frame(maxWidth: .infinity) }
                    .buttonStyle(.borderedProminent).disabled(preparing || running || readyCount == 0 || !current)
            }
            if running {
                Button(signerTitle: "停止后续提交", role: .destructive) { stopRequested = true }.disabled(stopRequested)
            } else if hasRun {
                Button(signerTitle: "完成，返回应用库") { dismiss() }
                Text("请在全局签名活动核对最终状态。结果待核对的任务必须先查询原任务，不要直接重新签名。") .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    @MainActor private func prepare() async {
        guard current, !preparing, rows.isEmpty, ServerBatchSigningPolicy.validSelection(selection.items.map(\.id)) else { return }
        preparing = true; defer { preparing = false }
        rows = selection.items.map { ServerBatchReviewRow(item: $0) }
        do {
            let config = try await client.syncConfiguration()
            guard current, !Task.isCancelled else { return }
            for i in rows.indices {
                guard current, !Task.isCancelled, !stopRequested else { return }
                let item = rows[i].item
                do {
                    let metadata = try await client.originalMetadata(id: item.id)
                    guard current, !Task.isCancelled else { return }
                    guard metadata.state == "AVAILABLE" else { rows[i].state = .blocked; rows[i].detail = "原始 IPA 不可用：" + OriginalFileState.label(metadata.state); continue }
                    let plan = try await client.syncPlan(appID: item.id)
                    guard current, !Task.isCancelled else { return }
                    guard plan.source_bundle_id == item.bundle_id else { rows[i].state = .blocked; rows[i].detail = "应用身份已变化，请重新选择。"; continue }
                    let review = ServerBatchExpectation(sourceBundleID: plan.source_bundle_id, targetBundleID: plan.target_bundle_id, family: plan.family, sourceExtensions: plan.source_extensions)
                    rows[i].expectation = review
                    rows[i].plan = plan
                    if review.isSimpleManual && plan.state == "WEB_MANUAL" {
                        rows[i].profiles = config.profiles.filter { ServerSyncPolicy.validID($0.id) && ServerBatchSigningPolicy.profileCovers($0.bundle_pattern, bundleID: review.sourceBundleID) }
                        rows[i].detail = "普通 IPA · 保留原始标识，不注入插件"
                    } else if plan.family != "manual", plan.state == "AUTO_PROFILE_SELECTED", let p = plan.profile, config.profiles.contains(p) {
                        rows[i].profiles = [p]
                        rows[i].detail = "服务器预设 · " + plan.target_bundle_id
                    } else {
                        rows[i].detail = "缺少专用配置，或需要逐组件授权审核。"
                    }
                    rows[i].profileID = ServerBatchSigningPolicy.defaultProfile(rows[i].profiles.map(\.id))
                    rows[i].state = rows[i].profiles.isEmpty ? .blocked : .ready
                    if rows[i].profiles.isEmpty && review.isSimpleManual { rows[i].detail = "没有匹配原始 Bundle ID 的签名配置。" }
                } catch {
                    guard current, !Task.isCancelled else { return }
                    rows[i].state = .blocked; rows[i].detail = error.localizedDescription
                }
            }
        } catch {
            guard current, !Task.isCancelled else { return }
            message = "读取服务器配置失败：" + error.localizedDescription
            for i in rows.indices { rows[i].state = .blocked; rows[i].detail = "未取得配置" }
        }
    }

    @MainActor private func execute() async {
        guard current, phase == .active, !preparing, !running, !hasRun else { return }
        let indices = rows.indices.filter { rows[$0].canSubmit }
        guard !indices.isEmpty else { return }
        running = true; hasRun = true; stopRequested = false
        defer { running = false }
        var ledger = ServerBatchRunLedger(ids: indices.map { rows[$0].id })
        for i in indices {
            guard current, !stopRequested, !Task.isCancelled else { ledger.stop(); break }
            let row = rows[i]
            guard let review = row.expectation, let plan = row.plan,
                  let profile = row.profiles.first(where: { $0.id == row.profileID }),
                  ledger.begin(row.id) else { ledger.stop(); break }
            let snapshot = ServerSigningReview(plan: plan, profile: profile, bindings: [:])
            rows[i].state = .submitting
            do {
                let receipt: ServerSignReceipt
                if review.isSimpleManual {
                    receipt = try await client.submitManualServer(appID: row.id, profileID: row.profileID, choices: ServerManualChoices(), review: snapshot, batchReview: review)
                } else {
                    receipt = try await client.submitServerPreset(appID: row.id, profileID: row.profileID, review: snapshot, batchReview: review)
                }
                _ = ledger.finish(row.id, confirmed: true)
                guard current else { return }
                rows[i].state = .queued; rows[i].jobID = receipt.id; rows[i].detail = "服务器已确认创建任务。"
            } catch {
                _ = ledger.finish(row.id, confirmed: false)
                guard current else { return }
                rows[i].state = .unknown; rows[i].detail = error.localizedDescription + "；先核对任务记录。"
                break
            }
        }
        guard current else { return }
        ledger.stop()
        for i in rows.indices where rows[i].state == .ready {
            rows[i].state = .notSubmitted; rows[i].detail = rows[i].included ? "本批未提交。" : "已从本批排除，未提交。"
        }
        message = "已入队 \(queuedCount) 项，需核对 \(unknownCount) 项；其余未提交。"
    }
}
