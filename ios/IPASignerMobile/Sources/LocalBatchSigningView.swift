import SwiftUI

private struct BatchSigningInput: Identifiable, Sendable {
    let approval: LocalFileDeletionApproval
    let ids: [String]
    let digest: String
    var id: URL { approval.url }
    var name: String { approval.url.lastPathComponent }
}

private struct BatchReviewFailure: LocalizedError {
    let name: String
    var errorDescription: String? { "\(name)：文件、组件或原始签名批次摘要无法通过核对。" }
}

/// Manual signing using one user-selected stored component set, one verified
/// identity, and a serial worker. Never installs or requests Apple authorization.
@MainActor struct LocalBatchSigningView: View {
    @ObservedObject var vault: DocumentVault
    var initialBatchID: UUID? = nil
    var initialRowID: UUID? = nil
    var expectedReceipt: LocalSignRecord? = nil
    @State private var focusedBatchID: UUID?
    @State private var focusedRowID: UUID?
    @State private var didSeedFocus = false
    @Environment(\.scenePhase) private var phase
    @State private var selection: Set<URL> = []
    @State private var fileQuery = ""
    @State private var groups: [LocalProfileLibrary.Summary] = []
    @State private var certificates: [URL] = []
    @State private var selectedGroup = ""
    @State private var selectedP12 = ""
    @State private var password = ""
    @State private var reviewed: [BatchSigningInput] = []
    @State private var reviewedGroup: LocalProfileLibrary.Summary?
    @State private var results: [String] = []
    @State private var message: String?
    @State private var scanning = false
    @State private var running = false
    @State private var stopRequested = false
    @State private var journals: [LocalBatchSigningJournal] = []
    @State private var resumed: LocalBatchSigningJournal?
    @State private var recoveryReviewFailure: String?
    @State private var journalReadable = true
    @State private var receiptOriginVerified = false
    @State private var receiptStates: [UUID: LocalBatchSigningJournal.State] = [:]
    @State private var installCandidates: [UUID: [String: String]] = [:]
    @State private var individualInstallDigests: [UUID: String] = [:]
    private static var activeBatch: UUID?
    @State private var worker: Task<ManualSigningResult, Error>?
    @State private var scanner: Task<[BatchSigningInput], Error>?
    private var busy: Bool { scanning || running }
    private var eligible: [VaultFile] {
        vault.files.filter { $0.suffix == "ipa" && ["user-original", "server-original", "unclassified"].contains(vault.classification($0)) }
    }
    private func recoverable(_ batch: LocalBatchSigningJournal) -> [LocalBatchSigningJournal.Row] {
        batch.recoverableRows(states: receiptStates, available: Set(eligible.map(\.name)))
    }
    private var selectable: [VaultFile] {
        guard let resumed else { return eligible }
        let names = Set(recoverable(resumed).map(\.name))
        return eligible.filter { names.contains($0.name) }
    }
    private var visibleFiles: [VaultFile] {
        selectable.filter { RecordSearch.matches(fileQuery, fields: [$0.name, vault.classification($0)]) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
    private var reviewReady: Bool {
        !reviewed.isEmpty && Set(reviewed.map(\.id)) == selection && reviewedGroup?.id == selectedGroup
    }
    private var ready: Bool { reviewReady && !selectedP12.isEmpty }
    var body: some View {
        List {
            Section("批次历史与恢复") {
                if !journalReadable { Text("批次记录不可读取，停止新签名。").foregroundStyle(.secondary) }
                if let resumed {
                    Text("恢复批次 · " + String(resumed.id.uuidString.prefix(8)) + "，可调整当前未开始项；不会创建新批次。") .font(.caption)
                    Button("退出恢复，建立新批次") { self.resumed = nil; recoveryReviewFailure = nil; selection = []; invalidate() }.disabled(busy)
                }
                if let rowID = focusedRowID, let batchID = focusedBatchID {
                    if expectedReceipt == nil {
                        Button(signerTitle: "查看该批次全部记录") { focusedRowID = nil }
                    }
                    if journalReadable,
                       let row = LocalBatchSigningJournal.focusedRow(batchID: batchID, rowID: rowID, in: journals),
                       let batch = journals.first(where: { $0.id == batchID }),
                       receiptFocusMatches(batchID: batchID, rowID: rowID) {
                        Label("指定签名任务", systemImage: "scope").font(.headline)
                        Text("批次 " + batchID.uuidString + " · 记录 " + rowID.uuidString).font(.caption2.monospaced()).foregroundStyle(.secondary)
                        journalRow(row, batch: batch)
                        Text("定位历史记录不会选择文件、签名或安装；继续前仍需重新审核。") .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text("指定签名记录不可读取、不存在或身份冲突；未自动选择其它任务。") .font(.caption).foregroundStyle(.orange)
                    }
                } else if expectedReceipt != nil {
                    Text("原批次入口身份未确认；不展示其他任务。") .font(.caption).foregroundStyle(.orange)
                } else {
                    if focusedBatchID != nil {
                        Button(signerTitle: "显示全部批次") { focusedBatchID = nil }
                        if !journals.contains(where: { $0.id == focusedBatchID }) {
                            Text("指定批次不可读取或不存在；未自动选择其它批次。").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    ForEach(journals.filter { focusedBatchID == nil || $0.id == focusedBatchID }) { batch in
                        DisclosureGroup("\(batch.created.formatted()) · \(batch.rows.count) 项") {
                            ForEach(batch.rows) { row in
                                journalRow(row, batch: batch)
                            }
                            if let artifacts = installCandidates[batch.id], !artifacts.isEmpty {
                                NavigationLink("预选可核对签名产物 · \(artifacts.count) 个") { LocalInstallView(vault: vault, initialArtifacts: artifacts) }
                                Text("同一主应用多个版本需单独选择；预选不提交安装。") .font(.caption).foregroundStyle(.secondary)
                            }
                            let count = recoverable(batch).count
                            Button("恢复可用未开始项 · \(count)") { restore(batch) }
                                .disabled(busy || count == 0 || !journalReadable)
                            if count < batch.queued.count {
                                Text("其余 \(batch.queued.count - count) 项缺少源文件或存在回执冲突，保留原记录。") .font(.caption).foregroundStyle(.orange)
                            }
                        }
                    }
                }
                if expectedReceipt == nil {
                    NavigationLink { LocalSigningHistoryView(vault: vault) } label: { SignerActionLabel(title: "核对签名回执 / 恢复产物入库", systemImage: "clock.arrow.circlepath") }
                }
            }.disabled(busy)
            if expectedReceipt == nil {
            Section("1 · 选择原始 IPA") {
                Text("仅普通应用；每批最多 \(LocalBatchSigningPolicy.maximumFiles) 个。未分类文件须由你确认是原始 IPA。") .font(.caption).foregroundStyle(.secondary)
                let unavailable = selection.subtracting(Set(selectable.map(\.url)))
                if !unavailable.isEmpty {
                    Text("有 \(unavailable.count) 个已选文件目前不可恢复，原批次记录仍保留。").font(.caption).foregroundStyle(.orange)
                    Button("仅移除不可用的选择") { selection.subtract(unavailable); invalidate() }
                }
                TextField("搜索文件名或分类", text: $fileQuery)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                HStack {
                    Button("选择当前结果") {
                        selection = BatchWorkspacePolicy.addingVisible(visibleFiles.map(\.url), to: selection, limit: LocalBatchSigningPolicy.maximumFiles)
                        invalidate()
                    }.disabled(selection.count >= LocalBatchSigningPolicy.maximumFiles || visibleFiles.allSatisfy { selection.contains($0.url) })
                    Spacer()
                    Button("清除全部选择") { selection = []; invalidate() }.disabled(selection.isEmpty)
                }.buttonStyle(.borderless)
                if visibleFiles.isEmpty { Text("没有匹配的原始 IPA").foregroundStyle(.secondary) }
                ForEach(visibleFiles) { file in
                    Toggle(file.name, isOn: Binding(get: { selection.contains(file.url) }, set: { enabled in
                        if enabled {
                            guard selectable.contains(where: { $0.url == file.url }), selection.count < LocalBatchSigningPolicy.maximumFiles else { return }
                            selection.insert(file.url)
                        } else { selection.remove(file.url) }
                        invalidate()
                    })).disabled(!selection.contains(file.url) && selection.count >= LocalBatchSigningPolicy.maximumFiles)
                }
                Text("已选择 \(selection.count) / \(LocalBatchSigningPolicy.maximumFiles) · 当前显示 \(visibleFiles.count) 个").font(.caption).foregroundStyle(.secondary)
            }.disabled(busy)
            Section("2 · 共同授权配置") {
                Picker("保存的组件配置", selection: $selectedGroup) {
                    Text("请选择").tag("")
                    ForEach(groups) { group in Text((group.presentation.favorite ? "★ " : "") + group.title + " · " + group.team).tag(group.id) }
                }.disabled(resumed != nil)
                Picker("加密 P12", selection: $selectedP12) {
                    Text("请选择").tag("")
                    ForEach(certificates, id: \.self) { file in Text(String(file.lastPathComponent.prefix(16))).tag(file.path) }
                }
                Button(signerTitle: "扫描组件并核对配置") { Task { await review() } }
                    .disabled(!LocalBatchSigningPolicy.validSelection(Array(selection)) || selectedGroup.isEmpty)
                if let failed = recoveryReviewFailure, resumed != nil {
                    Text(failed + "：未通过本次重新核对，可能是文件、组件或摘要变化。原记录保留。")
                        .font(.caption).foregroundStyle(.orange)
                    if selection.contains(where: { $0.lastPathComponent == failed }) {
                        Button("仅排除此项并重新审核其余选择") {
                            selection = Set(selection.filter { $0.lastPathComponent != failed })
                            recoveryReviewFailure = nil; invalidate()
                        }
                    }
                }
                if let reviewedGroup {
                    Text("已核对配置 · " + reviewedGroup.team).font(.caption)
                }
                ForEach(reviewed) { row in
                    VStack(alignment: .leading) {
                        Text(row.name).font(.subheadline)
                        Text(row.ids.joined(separator: " · ")).font(.caption2).foregroundStyle(.secondary)
                        Text("SHA-256: " + String(row.digest.prefix(12)) + "…").font(.caption2.monospaced())
                    }
                }
            }.disabled(busy)
            Section("3 · 执行") {
                if resumed == nil {
                    Button(signerTitle: "保存已核对批次，稍后签名") { saveReviewedBatch() }
                        .disabled(busy || !journalReadable || !reviewReady || phase != .active)
                    Text("仅保存原文件摘要、组件和配置身份；恢复后必须重新核对、选择 P12 并确认。") .font(.caption).foregroundStyle(.secondary)
                }
                SecureField("P12 密码（可为空）", text: $password).textContentType(.password).disabled(busy)
                Button(signerTitle: "确认签名已核对的 \(reviewed.count) 个 IPA") { Task { await execute() } }
                    .disabled(!ready || busy || !journalReadable)
                if running {
                    Button(signerTitle: "停止后续签名", role: .destructive) { stop() }.disabled(stopRequested)
                }
                if scanning { Button(signerTitle: "取消扫描", role: .destructive) { stop() }.disabled(stopRequested) }
                if scanning || running { ProgressView(scanning ? "正在读取 IPA…" : "正在处理签名队列…") }
                if let message { Text(message).font(.caption).foregroundStyle(.secondary) }
                ForEach(Array(results.enumerated()), id: \.offset) { row in Text(row.element).font(.caption) }
                Text("签名串行执行，完成的产物会立即入库。失败保留原文件，取消不回滚已完成产物；不会自动安装或续期。Apple 信任与真机安装尚未验证。") .font(.caption).foregroundStyle(.secondary)
                NavigationLink { LocalSigningHistoryView(vault: vault) } label: { SignerActionLabel(title: "查看签名历史 / 恢复入库", systemImage: "clock.arrow.circlepath") }.disabled(busy)
            }
            }
        }.navigationTitle(expectedReceipt == nil ? "批量本机签名" : "原签名批次行")
            .onAppear {
                if !didSeedFocus { focusedBatchID = initialBatchID; focusedRowID = initialRowID; didSeedFocus = true }
                if expectedReceipt == nil { reload() } else { reloadJournals() }
            }
            .onChange(of: selectedGroup) { _ in invalidate() }
            .onChange(of: selectedP12) { _ in password = "" }
            .onChange(of: phase) { value in
                if value != .active { stop(); invalidate(); receiptOriginVerified = false; recoveryReviewFailure = nil }
                else if expectedReceipt != nil { reloadJournals() }
                else { reload() }
            }
            .onDisappear { stop() }
    }
    @ViewBuilder private func journalRow(_ row: LocalBatchSigningJournal.Row, batch: LocalBatchSigningJournal) -> some View {
        VStack(alignment: .leading) {
            Text(row.name).font(.subheadline)
            Text(stateTitle(receiptStates[row.id] ?? .review)).font(.caption).foregroundStyle(.secondary)
            let disposition = batch.recoveryDisposition(row: row, states: receiptStates, available: Set(eligible.map(\.name)),
                configurationMatches: groups.contains(where: { $0.id == batch.groupID && $0.profileSHA256 == batch.profileDigests }))
            if expectedReceipt == nil && disposition == .missingSource {
                Text("源文件缺失或归类变化，保留原记录；不可恢复此项。") .font(.caption).foregroundStyle(.orange)
            } else if expectedReceipt == nil && disposition == .changedConfiguration {
                Text("原授权配置缺失或摘要变化，须恢复原配置后重新审核。") .font(.caption).foregroundStyle(.orange)
            }
            if expectedReceipt == nil && disposition == .awaitingReview {
                Button(signerTitle: "仅恢复此未开始项") { restore(batch, rowID: row.id) }.buttonStyle(.borderless)
            }
            if expectedReceipt == nil && (receiptStates[row.id] == .recorded || receiptStates[row.id] == .pendingPublication) {
                NavigationLink { LocalSigningHistoryView(vault: vault, recordID: row.id) } label: { SignerActionLabel(title: "查看该项签名记录 / 入库", systemImage: "doc.text.magnifyingglass") }
            }
            if expectedReceipt == nil, let digest = individualInstallDigests[row.id] {
                NavigationLink("核对并安装此签名产物") { LocalInstallView(vault: vault, initialArtifacts: [row.outputName: digest]) }
            }
        }
    }
    private func receiptFocusMatches(batchID: UUID, rowID: UUID) -> Bool {
        guard let expectedReceipt else { return true }
        return receiptOriginVerified && expectedReceipt.id == rowID && initialBatchID == batchID
    }
    private func journalStore() throws -> LocalBatchSigningJournal.Store {
        .init(directory: try vault.signHistory().file.deletingLastPathComponent().appendingPathComponent("batch-signing", isDirectory: true))
    }
    private func stateTitle(_ state: LocalBatchSigningJournal.State) -> String {
        switch state {
        case .queued: return "未开始 · 可重新审核"
        case .started, .review: return "待核对 · 不自动重试"
        case .recorded: return "签名历史已记录（未验证安装）"
        case .pendingPublication: return "待恢复入库 · 不重复签名"
        }
    }
    private func restore(_ batch: LocalBatchSigningJournal, rowID: UUID? = nil) {
        guard !busy, Self.activeBatch == nil, !batch.queued.isEmpty else { return }
        reload()
        guard journalReadable, journals.contains(batch), let group = groups.first(where: { $0.id == batch.groupID && $0.profileSHA256 == batch.profileDigests }) else {
            message = "批次或描述文件已变化，不能继续旧批次。"; return
        }
        let available = recoverable(batch).filter { rowID == nil || $0.id == rowID }
        let urls = available.map { vault.directory.appendingPathComponent($0.name) }
        guard !urls.isEmpty, Set(urls).isSubset(of: Set(eligible.map(\.url))) else { message = "没有可恢复的未开始项。"; return }
        resumed = batch; recoveryReviewFailure = nil; selection = Set(urls); selectedGroup = group.id; selectedP12 = ""; password = ""; invalidate()
        message = "已选中 \(urls.count) 个可恢复项。请重新扫描、选择 P12 并确认。"
    }
    private func reloadJournals() {
        receiptOriginVerified = false
        do {
            journals = try journalStore().all(); journalReadable = true
            let history = try vault.signHistory().load(), pending = try vault.manualPublications().pending()
            let rows = journals.flatMap { $0.rows }; guard Set(rows.map(\.id)).count == rows.count else { throw LocalBatchSigningJournal.Store.Failure.invalid }
            if let expectedReceipt {
                receiptOriginVerified = LocalReceiptProjection.exactPublication(expectedReceipt, history: history, pending: pending) &&
                    LocalBatchSigningJournal.receiptOrigin(expectedReceipt, in: journals)?.batchID == initialBatchID && initialBatchID != nil && initialRowID == expectedReceipt.id
            }
            receiptStates = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0.evidence(history: history, pending: pending)) })
            let available = Set(vault.files.filter { vault.classification($0) == "local-experimental-signed" }.map(\.name))
            installCandidates = Dictionary(uniqueKeysWithValues: journals.map { ($0.id, $0.installCandidates(history: history, pending: pending, available: available)) })
            individualInstallDigests = Dictionary(uniqueKeysWithValues: journals.flatMap { journal in
                journal.rows.compactMap { row -> (UUID, String)? in
                    guard let digest = journal.installCandidate(row: row, history: history, pending: pending, available: available)?.outputSHA256 else { return nil }
                    return (row.id, digest)
                }
            })
        } catch { journalReadable = false; journals = []; receiptStates = [:]; installCandidates = [:]; individualInstallDigests = [:]; message = "批次或签名回执不可读取，未开始新操作。" }
    }
    private func invalidate() { reviewed = []; reviewedGroup = nil }
    private func stop() { password = ""; stopRequested = true; scanner?.cancel(); worker?.cancel() }
    private func reload() {
        vault.refresh(); reloadJournals()
        do { groups = try LocalProfileLibrary.summaries().sorted { if $0.presentation.favorite != $1.presentation.favorite { return $0.presentation.favorite }; return $0.expiry > $1.expiry }; certificates = try LocalP12Library.entries() }
        catch { groups = []; certificates = []; message = "证书或配置不可读取，未修改原始记录。" }
    }
    private func review() async {
        guard phase == .active, !busy, let group = groups.first(where: { $0.id == selectedGroup }),
              LocalBatchSigningPolicy.validSelection(Array(selection)) else { return }
        invalidate(); recoveryReviewFailure = nil; scanning = true; stopRequested = false; results = []; message = nil
        defer { scanning = false; scanner = nil }
        var urls = selection.sorted { $0.path < $1.path }
        let groupIDs = group.ids
        let prior = resumed
        vault.refresh(); reloadJournals()
        guard journalReadable, Set(urls).isSubset(of: Set(eligible.map(\.url))) else { message = "文件库或批次记录已变化，请重新选择。"; return }
        if let prior {
            guard journals.contains(prior), let ordered = prior.orderedRecoveryNames(Set(urls.map(\.lastPathComponent)), states: receiptStates, available: Set(eligible.map(\.name))) else {
                message = "恢复选择已变化，请重新选择可恢复项。"; return
            }
            urls = ordered.map { vault.directory.appendingPathComponent($0) }
        }
        do {
            let scanURLs = urls
            let scan = Task.detached(priority: .utility) { () throws -> [BatchSigningInput] in
                try scanURLs.map { url in
                    do {
                        try Task.checkCancellation()
                        guard let approval = LocalFileDeletionApproval.capture(url), approval.size > 0,
                              approval.size <= 4 * 1024 * 1024 * 1024 else { throw VaultError.unsafeSource }
                        let info = try ArchiveWorkbench.inspect(url)
                        guard let main = info.bundleID else { throw VaultError.unsupported }
                        let ids = [main] + info.extensionIDs.sorted()
                        guard LocalBatchSigningPolicy.ordinaryComponents(ids, serverRequired: NativeLocalPreset.requiresServer(ids), targets: NativeLocalPreset.targetIDs(ids)),
                              LocalProfileReusePolicy.permits(requested: ids, saved: groupIDs, exactOnly: false) else { throw VaultError.unsupported }
                        let digest = try PersonalSignRequest.digest(url)
                        guard approval.unchanged else { throw VaultError.unsafeSource }
                        return .init(approval: approval, ids: ids, digest: digest)
                    } catch is CancellationError { throw CancellationError() }
                    catch { throw BatchReviewFailure(name: url.lastPathComponent) }
                }
            }
            scanner = scan
            let rows = try await scan.value
            guard phase == .active, !stopRequested, !Task.isCancelled, Set(rows.map(\.id)) == selection, selectedGroup == group.id else { return }
            if let prior {
                reloadJournals()
                guard journalReadable, resumed == prior, try journalStore().load(prior.id) == prior,
                      group.id == prior.groupID, group.profileSHA256 == prior.profileDigests else { throw VaultError.unsafeSource }
                for item in rows {
                    guard prior.queued.contains(where: { receiptStates[$0.id] == .queued && $0.name == item.name && $0.digest == item.digest && $0.components == item.ids }) else {
                        throw BatchReviewFailure(name: item.name)
                    }
                }
            }
            let profiles = try LocalProfileLibrary.load(ids: group.ids)
            guard LocalProfileLibrary.profileDigests(profiles) == group.profileSHA256 else { throw LocalProfileMetadata.Failure.invalid }
            _ = try plans(rows, profiles: profiles)
            reviewed = rows; reviewedGroup = group; message = "核对完成，请选择 P12 并确认签名。"
        } catch is CancellationError { message = "已取消扫描，未开始签名。" }
        catch let error as BatchReviewFailure {
            if prior != nil, phase == .active, !stopRequested, !Task.isCancelled { recoveryReviewFailure = error.name }
            message = "批次核对失败：" + error.localizedDescription + " 请检查文件、组件和授权配置，或取消选择该项后重新审核。"
        }
        catch { message = "批次核对失败：" + error.localizedDescription + " 请检查文件、组件和授权配置，或取消选择该项后重新审核。" }
    }
    private func plans(_ rows: [BatchSigningInput], profiles: [LocalProfileMetadata]) throws -> [LocalProfilePlan] {
        let values = rows.map { LocalProfilePlan.evaluate(ids: $0.ids, profiles: profiles) }
        guard values.allSatisfy(\.completeMetadata),
              !LocalBatchSigningPolicy.commonCertificates(values.map(\.commonCertificateHashes)).isEmpty else { throw LocalSigningIdentity.Failure.notAuthorized }
        return values
    }
    /// Save an explicitly reviewed, unstarted batch without importing a key or
    /// performing any signing. The restored batch requires a new review.
    private func saveReviewedBatch() {
        guard phase == .active, !busy, reviewReady, journalReadable, resumed == nil,
              Self.activeBatch == nil, let group = reviewedGroup else { return }
        do {
            vault.refresh(); reloadJournals()
            guard journalReadable, reviewed.allSatisfy({ row in row.approval.unchanged && eligible.contains(where: { $0.url == row.id }) }) else { throw VaultError.unsafeSource }
            let profiles = try LocalProfileLibrary.load(ids: group.ids)
            guard LocalProfileLibrary.profileDigests(profiles) == group.profileSHA256 else { throw VaultError.unsafeSource }
            _ = try plans(reviewed, profiles: profiles)
            let now = Date()
            let draft = LocalBatchSigningJournal(id: UUID(), created: now, groupID: group.id, profileDigests: group.profileSHA256,
                rows: reviewed.map { .init(id: UUID(), name: $0.name, digest: $0.digest, components: $0.ids, updated: now) })
            try journalStore().create(draft)
            resumed = draft; selectedP12 = ""; password = ""; invalidate(); reloadJournals()
            message = "已保存未开始批次；继续前请重新扫描、选择 P12 并确认。"
        } catch { message = "未保存批次：" + error.localizedDescription }
    }
    private func execute() async {
        guard phase == .active, !busy, ready, journalReadable, Self.activeBatch == nil, let group = reviewedGroup else { return }
        let lease = UUID(); Self.activeBatch = lease
        running = true; stopRequested = false; results = []; message = nil
        defer { Self.activeBatch = nil; running = false; worker = nil; password = ""; resumed = nil; invalidate(); vault.refresh(); reloadJournals() }
        let rows = reviewed
        do {
            let p12 = URL(fileURLWithPath: selectedP12)
            guard try LocalP12Library.entries().contains(p12) else { throw VaultError.unsafeSource }
            let profiles = try LocalProfileLibrary.load(ids: group.ids)
            guard LocalProfileLibrary.profileDigests(profiles) == group.profileSHA256 else { throw LocalProfileMetadata.Failure.invalid }
            let approved = try plans(rows, profiles: profiles)
            let identity = try LocalSigningIdentity.load(p12, password: password, authorizedCertificates: LocalBatchSigningPolicy.commonCertificates(approved.map(\.commonCertificateHashes)))
            password = ""
            let publications = try vault.manualPublications()
            let store = try journalStore()
            reloadJournals()
            guard journalReadable else { throw LocalBatchSigningJournal.Store.Failure.invalid }
            var journal: LocalBatchSigningJournal
            if let prior = resumed {
                guard try store.load(prior.id) == prior, prior.groupID == group.id, prior.profileDigests == group.profileSHA256,
                      rows.allSatisfy({ row in prior.queued.contains { receiptStates[$0.id] == .queued && $0.name == row.name && $0.digest == row.digest && $0.components == row.ids } }) else { throw VaultError.unsafeSource }
                journal = prior
            } else {
                journal = .init(id: lease, created: Date(), groupID: group.id, profileDigests: group.profileSHA256,
                                rows: rows.map { .init(id: UUID(), name: $0.name, digest: $0.digest, components: $0.ids, updated: Date()) })
                try store.create(journal)
            }
            for row in rows {
                if phase != .active || stopRequested || Task.isCancelled { break }
                // An input can disappear after review. Skip only that unstarted
                // row; authorization or durable store failures still stop the batch.
                vault.refresh()
                guard row.approval.unchanged, eligible.contains(where: { $0.url == row.id }) else {
                    results.append(row.name + "：源文件已变化或不可用，保留未开始记录")
                    continue
                }
                do {
                    let current = try LocalProfileLibrary.load(ids: group.ids)
                    guard LocalProfileLibrary.profileDigests(current) == group.profileSHA256 else { throw VaultError.unsafeSource }
                    let exact = current.filter { profile in row.ids.contains { profile.appID == profile.team + "." + $0 } }
                    let plan = LocalProfilePlan.evaluate(ids: row.ids, profiles: exact)
                    guard plan.completeMetadata, plan.commonCertificateHashes.contains(identity.certificateSHA256) else { throw LocalSigningIdentity.Failure.notAuthorized }
                    guard let entry = journal.queued.first(where: { $0.name == row.name && $0.digest == row.digest && $0.components == row.ids }) else { throw LocalBatchSigningJournal.Store.Failure.conflict }
                    // Recheck this row against durable evidence immediately before its start.
                    guard entry.evidence(history: try vault.signHistory().load(), pending: try publications.pending()) == .queued else {
                        results.append(row.name + "：回执冲突，保留记录，未签名")
                        continue
                    }
                    let id = entry.id, output = vault.directory.appendingPathComponent(entry.outputName)
                    journal = try store.advance(journal, row: id, to: .started)
                    let raw = exact.map(\.rawCMS), expiry = plan.earliestExpiry
                    let task = Task.detached(priority: .userInitiated) {
                        try ManualSigningResult.build(source: row.id, approval: row.approval, sourceIDs: row.ids, profiles: raw, identity: identity, destination: output, id: id, targets: row.ids, expiry: expiry, publications: publications, expectedSourceDigest: row.digest)
                    }
                    worker = task
                    let result = try await task.value
                    worker = nil
                    do {
                        guard let approval = result.approval, approval.unchanged else { throw VaultError.unsafeSource }
                        try vault.finishManualPublication(result.record, file: result.output, approval: approval)
                        journal = try store.advance(journal, row: id, to: .recorded)
                        results.append(row.name + "：产物已入库（未验证安装）")
                    } catch {
                        results.append(row.name + "：产物或回执待核对")
                        do { journal = try store.advance(journal, row: id, to: .pendingPublication) }
                        catch { message = "批次状态保存失败，停止后续项。"; break }
                    }
                } catch is CancellationError { results.append(row.name + "：已取消，已开始项需核对"); break }
                catch {
                    worker = nil; results.append(row.name + "：未完成 · " + error.localizedDescription)
                    if let entry = journal.rows.first(where: { $0.name == row.name && $0.state == .started }) {
                        do { journal = try store.advance(journal, row: entry.id, to: .review) }
                        catch { message = "批次状态保存失败，停止后续项。"; break }
                    } else { break } // No durable start: leave this and remaining rows queued.
                }
            }
            if message == nil { message = "已处理 \(results.count) / \(rows.count) 项。未开始项可重新审核；已开始项不自动重试。" }
        } catch { message = "未开始批量签名：" + error.localizedDescription }
    }
}

/// Independent read results; unreadable stores must not be displayed as zero.
@MainActor struct LocalTaskCenterView: View {
    @ObservedObject var vault: DocumentVault
    @ObservedObject private var renewal = LocalRenewalWorkspace.shared
    @ObservedObject private var installer = LocalDeviceInstaller.shared
    @Environment(\.scenePhase) private var phase
    @Environment(\.dynamicTypeSize) private var dynamicType
    @State private var signed: Int?
    @State private var pending: Int?
    @State private var installCount: Int?
    @State private var unresolved: Int?
    @State private var batchCount: Int?
    @State private var queuedCount: Int?
    @State private var batchReviewCount: Int?
    @State private var attentionRecords: [LocalInstallRecord] = []
    @State private var attentionReadable = false
    @State private var signingRows: [LocalBatchSigningJournal.WorkbenchRow]?
    @State private var publicationRows: [LocalSignRecord]?
    @State private var receiptHistory: [LocalSignRecord]?
    @State private var receiptInstalls: [LocalInstallRecord]?
    @State private var receiptPlans: [LocalRenewalPlan]?
    @State private var publicationIndex: [String: LocalReceiptProjection.VersionChainSummary]?
    @State private var publicationFilter = LocalReceiptProjection.VersionChainFilter.all
    @State private var visibleWorkbench = false
    private var receiptCoverage: [LocalReceiptProjection.WorkbenchStageCoverage] {
        LocalReceiptProjection.workbenchCoverage(history: receiptHistory, pending: publicationRows, installs: receiptInstalls, plans: receiptPlans)
    }
    @State private var taskQuery = ""
    @State private var category: LocalTaskCategory = .all
    private var shownSigning: [LocalBatchSigningJournal.WorkbenchRow] {
        (signingRows ?? []).filter { item in
            category.includes(.signing) && RecordSearch.matches(taskQuery, fields: [item.row.name, item.id.uuidString, item.batchID.uuidString, signingTitle(item.category)] + item.row.components)
        }
    }
    private var shownPublications: [LocalSignRecord] {
        (publicationRows ?? []).reversed().filter { category.includes(.publication) && RecordSearch.matches(taskQuery, fields: [$0.sourceName, $0.outputName, $0.id.uuidString] + $0.bundleIDs) &&
            publicationFilter.matches(LocalReceiptProjection.VersionChainFilter.state(publication: $0, index: publicationIndex)) }
    }
    private var shownInstalls: [LocalInstallRecord] {
        attentionRecords.filter { category.includes(.installation) && RecordSearch.matches(taskQuery, fields: [$0.artifactName, $0.id.uuidString, $0.build ?? "", installTitle($0)] + $0.bundleIDs) }
    }
    private var renewalRows: [LocalRenewalPlan]? {
        guard let receiptPlans else { return nil }
        return LocalRenewalPlan.attentionPlans(receiptPlans, at: Date())
    }
    private var shownRenewals: [LocalRenewalPlan] {
        guard category.includes(.renewal) else { return [] }
        return (renewalRows ?? []).filter { plan in
            RecordSearch.matches(taskQuery, fields: [plan.sourceName, plan.accountAlias, plan.id.uuidString, plan.pendingOperation?.uuidString ?? "", renewalTitle(plan)] + plan.bundleIDs)
        }
    }
    private func renewalRow(_ plan: LocalRenewalPlan, operation: UUID?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(plan.sourceName, systemImage: "calendar.badge.clock").font(.subheadline.weight(.medium))
            Text(renewalTitle(plan) + " · " + plan.accountAlias).font(.caption).foregroundStyle(.secondary)
            if let operation { Text("待核对操作：" + operation.uuidString).font(.caption2.monospaced()).foregroundStyle(.orange) }
            else if plan.pendingOperation != nil { Text("待核对操作未唯一匹配；进入计划检查。") .font(.caption2).foregroundStyle(.orange) }
            if let expiry = plan.installedExpiry { Text("已确认到期：" + expiry.formatted(date: .abbreviated, time: .shortened)).font(.caption2).foregroundStyle(.secondary) }
        }
    }
    private func renewalTitle(_ plan: LocalRenewalPlan) -> String {
        LocalRenewalStatus.classify(bound: plan.personal != nil, pending: plan.pendingOperation != nil,
            authenticationPaused: plan.retryAfter == .distantFuture, sourceChanged: plan.requiresSourceUpdate,
            expiry: plan.installedExpiry, leadHours: plan.leadHours, now: Date()).title
    }
    private func signingTitle(_ category: LocalBatchSigningJournal.WorkbenchRow.Category) -> String {
        switch category {
        case .ready: return "未开始 · 可重新审核"
        case .missing: return "源文件缺失或归类变化"
        case .review: return "待核对 · 不自动重签"
        }
    }
    private func installTitle(_ record: LocalInstallRecord) -> String {
        switch record.state {
        case .transferFailed: return "传输失败 · 未提交安装"
        case .transferring: return "正在传输或等待核对"
        case .installing: return "已开始安装 · 需核对"
        default: return "未确认 · 需核对原回执"
        }
    }
    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 12) {
                    Label("本机任务工作台", systemImage: "list.bullet.rectangle.portrait").font(.title2.bold())
                    if dynamicType.isAccessibilitySize {
                        VStack(spacing: 8) { taskMetrics }
                    } else {
                        HStack(spacing: 8) { taskMetrics }
                    }
                    Text("待处理任务保留独立记录；请进入对应功能核对后继续。").font(.caption).foregroundStyle(.secondary)
                }.padding(16).signerHero().listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0)).listRowBackground(Color.clear)
            }
            Section("操作与历史") {
                NavigationLink { LocalReceiptHistoryView(vault: vault) } label: {
                    SignerSettingsRow(title: "统一操作回执", symbol: "clock.arrow.circlepath", color: .blue, subtitle: "签名 · 待入库 · 安装 · 续期")
                }
                NavigationLink { LocalReceiptHistoryView(vault: vault, attentionOnly: true) } label: {
                    SignerSettingsRow(title: "异常及待核对历史", symbol: "exclamationmark.bubble", color: .orange, subtitle: "历史回执筛选 · 不自动重试")
                }
            }
            Section("各阶段历史回执") {
                ForEach(receiptCoverage) { coverage in
                    let title = receiptStageTitle(coverage.stage)
                    NavigationLink { LocalReceiptHistoryView(vault: vault, initialStage: coverage.stage) } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            SignerSettingsRow(title: title + "历史", symbol: "clock.arrow.circlepath", value: label(coverage.total))
                            if let recorded = coverage.recorded, let attention = coverage.attention,
                               let unknown = coverage.unknown, let failed = coverage.failed {
                                Text("已记录 \(recorded) · 需处理 \(attention) · 待核对 \(unknown) · 失败 \(failed)")
                                    .font(.caption2).foregroundStyle(.secondary)
                            } else {
                                Text("历史来源不可读取或身份冲突，未推定为空。") .font(.caption2).foregroundStyle(.orange)
                            }
                        }
                    }
                    if let count = coverage.reviewCount, count > 0 {
                        NavigationLink { LocalReceiptHistoryView(vault: vault, attentionOnly: true, initialStage: coverage.stage) } label: {
                            SignerActionLabel(title: title + "历史异常（\(count)）", systemImage: "exclamationmark.circle")
                        }
                    }
                }
                Text("按全部已读本机回执统计，不受待处理任务搜索影响；无回执不代表未开始，历史异常不等于实时待办或设备状态。")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            Section("本机签名") {
                NavigationLink { LocalBatchSigningView(vault: vault) } label: { SignerSettingsRow(title: "批量签名与恢复", symbol: "square.stack.3d.up", value: label(batchCount), subtitle: "未开始项：" + label(queuedCount) + " · 待核对：" + label(batchReviewCount)) }
                NavigationLink { LocalSigningHistoryView(vault: vault) } label: { SignerSettingsRow(title: "签名历史", symbol: "clock.arrow.circlepath", value: label(signed), subtitle: "未完成入库：" + label(pending)) }
                NavigationLink { LocalCertificateCenterView() } label: { SignerSettingsRow(title: "证书及描述文件", symbol: "checkmark.shield") }
            }
            Section("设备与续期") {
                NavigationLink { LocalInstallView(vault: vault) } label: { SignerSettingsRow(title: "安装任务与记录", symbol: "iphone.and.arrow.forward", value: label(installCount), subtitle: "待核对：" + label(unresolved)) }
                NavigationLink { LocalFreeRenewalView(vault: vault) } label: { SignerSettingsRow(title: "续期计划", symbol: "calendar.badge.clock", value: label(receiptPlans?.count), subtitle: "需处理：" + label(renewalRows?.count)) }
                NavigationLink { LocalDeviceAppsView(vault: vault) } label: { SignerSettingsRow(title: "设备应用", symbol: "square.grid.2x2") }
            }
            Section("待处理任务") {
                Picker("分类", selection: $category) {
                    ForEach(LocalTaskCategory.allCases) { value in Text(value.title).tag(value) }
                }.pickerStyle(.menu)
                Text("当前匹配 \(shownSigning.count + shownPublications.count + shownInstalls.count + shownRenewals.count) 项；不可读取的记录不计入。") .font(.caption).foregroundStyle(.secondary)
                if !taskQuery.isEmpty || category != .all || publicationFilter != .all {
                    Button(signerTitle: "清除筛选") { taskQuery = ""; category = .all; publicationFilter = .all }
                }
            }
            if category.includes(.signing) {
                Section("需处理的签名批次") {
                    if signingRows == nil { Text("签名批次或回执不可读取。") .foregroundStyle(.secondary) }
                    else if shownSigning.isEmpty { Text("暂无匹配的签名批次项") .foregroundStyle(.secondary) }
                    ForEach(shownSigning) { item in
                        NavigationLink { LocalBatchSigningView(vault: vault, initialBatchID: item.batchID, initialRowID: item.row.id) } label: {
                            SignerSettingsRow(title: item.row.name, symbol: item.category == .ready ? "clock" : "exclamationmark.circle", subtitle: signingTitle(item.category))
                        }
                    }
                }
            }
            if category.includes(.publication) {
                Section("待恢复入库") {
                    Picker("待入库操作链筛选", selection: $publicationFilter) {
                        ForEach(LocalReceiptProjection.VersionChainFilter.allCases.filter { $0 != .notApplicable }) { state in Text(state.label).tag(state) }
                    }
                    if publicationRows == nil { Text("入库记录不可读取。") .foregroundStyle(.secondary) }
                    else if shownPublications.isEmpty { Text("暂无匹配的待入库记录") .foregroundStyle(.secondary) }
                    ForEach(shownPublications) { record in
                        NavigationLink { LocalSigningHistoryView(vault: vault, recordID: record.id) } label: {
                            SignerSettingsRow(title: record.sourceName, symbol: "tray.and.arrow.down", subtitle: "核对指定产物后恢复 · 不重签")
                        }
                        let state = LocalReceiptProjection.VersionChainFilter.state(publication: record, index: publicationIndex)
                        Text(state.label).font(.caption).foregroundStyle(.secondary)
                        if phase == .active, let summary = LocalReceiptProjection.VersionChainSummary.lookup(publication: record, index: publicationIndex) {
                            Text(summary.statusDetail).font(.caption2).foregroundStyle(.secondary)
                            NavigationLink { LocalReceiptHistoryView(vault: vault, publication: record) } label: {
                                SignerActionLabel(title: "关联历史回执", systemImage: "clock.arrow.circlepath")
                            }
                            if summary.latestReviewCount > 0 {
                                NavigationLink { LocalReceiptHistoryView(vault: vault, publication: record, initialReview: true) } label: {
                                    SignerActionLabel(title: "该产物最新异常", systemImage: "exclamationmark.circle")
                                }
                            }
                        } else { Text("原产物身份未确认；不进入其他产物。") .font(.caption2).foregroundStyle(.orange) }
                    }
                }
            }
            if category.includes(.installation) {
            Section("需处理的安装记录") {
                if !attentionReadable { Text("安装历史不可读取，未判定待处理数量。") .foregroundStyle(.secondary) }
                else if shownInstalls.isEmpty { Text("暂无匹配的待处理安装记录") .foregroundStyle(.secondary) }
                ForEach(shownInstalls) { record in
                    NavigationLink { LocalInstallView(vault: vault, initialReceiptID: record.id) } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Label(record.bundleIDs.first ?? record.artifactName, systemImage: record.state == .transferFailed ? "arrow.clockwise.circle" : "exclamationmark.circle").font(.subheadline.weight(.medium))
                            Text(installTitle(record)).font(.caption).foregroundStyle(.secondary)
                            Text(record.created.formatted(date: .abbreviated, time: .shortened)).font(.caption2).foregroundStyle(.secondary)
                        }
                        if phase == .active, let target = LocalReceiptProjection.installationChainEntry(record, history: receiptHistory, pending: publicationRows, installs: receiptInstalls) {
                            NavigationLink { LocalReceiptHistoryView(vault: vault, publication: target.publication, origin: target.origin, expectedOriginReceipt: target.receipt) } label: {
                                SignerActionLabel(title: "核对原安装与签名产物", systemImage: "doc.text.magnifyingglass")
                            }
                        }
                    }
                }
            }
            }
            if category.includes(.renewal) {
                Section("需处理的续期计划") {
                    if renewalRows == nil { Text("续期计划不可读取或存在重复记录 ID。") .foregroundStyle(.secondary) }
                    else if shownRenewals.isEmpty { Text("暂无匹配的待处理续期计划") .foregroundStyle(.secondary) }
                    ForEach(shownRenewals) { plan in
                        if let operation = plan.pendingAttemptID(in: receiptPlans ?? []) {
                            NavigationLink { LocalFreeRenewalView(vault: vault, focusID: plan.id, attemptID: operation) } label: {
                                renewalRow(plan, operation: operation)
                            }
                        } else {
                            NavigationLink { LocalFreeRenewalView(vault: vault, focusID: plan.id) } label: {
                                renewalRow(plan, operation: nil)
                            }
                        }
                    }
                }
            }
            Text("统计来源为本机持久化记录，不代表实时设备状态；进入对应页面核对或恢复。") .font(.caption).foregroundStyle(.secondary)
        }.navigationTitle("本机任务工作台").searchable(text: $taskQuery, prompt: "文件、账户、Bundle ID、记录 ID").onAppear { visibleWorkbench = true; reload() }.refreshable { reload() }
            .onChange(of: phase) { value in if value == .active { reload() } else { invalidateSnapshot() } }
            .onDisappear { visibleWorkbench = false }
            .onChange(of: installer.records) { _ in if visibleWorkbench, phase == .active { reloadInstallSnapshot(); rebuildPublicationIndex() } }
            .onChange(of: renewal.plans) { _ in refreshPlanSnapshot() }
            .onChange(of: renewal.plansReadable) { _ in refreshPlanSnapshot() }
    }
    @ViewBuilder private var taskMetrics: some View {
        SignerMetric(title: "待签名", value: label(queuedCount))
        SignerMetric(title: "待入库", value: label(pending))
        SignerMetric(title: "待核对安装", value: label(unresolved))
    }
    private func receiptStageTitle(_ stage: LocalReceiptProjection.Stage) -> String {
        switch stage {
        case .signing: return "签名"
        case .publication: return "入库"
        case .installation: return "安装"
        case .renewal: return "续期"
        }
    }
    private func label(_ count: Int?) -> String { count.map { String($0) } ?? "不可读取" }
    private func invalidateSnapshot() {
        receiptHistory = nil; publicationRows = nil; receiptInstalls = nil; receiptPlans = nil; publicationIndex = nil
        signed = nil; pending = nil; installCount = nil; unresolved = nil; batchCount = nil; queuedCount = nil; batchReviewCount = nil
        attentionRecords = []; attentionReadable = false; signingRows = nil
    }
    private func rebuildPublicationIndex() {
        guard phase == .active else { publicationIndex = nil; return }
        publicationIndex = LocalReceiptProjection.versionChainIndex(history: receiptHistory, pending: publicationRows,
            installs: receiptInstalls, plans: receiptPlans, outputNames: Set((publicationRows ?? []).map(\.outputName)))
    }
    private func refreshPlanSnapshot() {
        guard visibleWorkbench else { return }
        guard phase == .active else { receiptPlans = nil; publicationIndex = nil; return }
        receiptPlans = renewal.plansReadable ? renewal.plans : nil
        rebuildPublicationIndex()
    }
    private func reloadInstallSnapshot() {
        guard phase == .active else { invalidateSnapshot(); return }
        do {
            let records = try LocalDeviceInstaller.shared.recordedInstalls()
            guard LocalReceiptProjection.installations(records) != nil else {
                receiptInstalls = nil; installCount = nil; unresolved = nil; attentionRecords = []; attentionReadable = false; return
            }
            receiptInstalls = records
            installCount = records.count; unresolved = records.filter { $0.unresolved || $0.inFlight }.count
            attentionRecords = LocalInstallRecord.attentionRecords(records); attentionReadable = true
        } catch { receiptInstalls = nil; installCount = nil; unresolved = nil; attentionRecords = []; attentionReadable = false }
    }
    private func reloadReceiptSources() {
        receiptHistory = try? vault.signHistory().load()
        publicationRows = try? vault.manualPublications().pending()
        signed = receiptHistory?.count; pending = publicationRows?.count
        reloadInstallSnapshot(); renewal.reload()
        receiptPlans = renewal.plansReadable ? renewal.plans : nil
        rebuildPublicationIndex()
    }
    private func reload() {
        guard visibleWorkbench else { return }
        guard phase == .active else { invalidateSnapshot(); return }
        vault.refresh()
        installer.reload()
        reloadReceiptSources()
        do {
            let root = try vault.signHistory().file.deletingLastPathComponent().appendingPathComponent("batch-signing", isDirectory: true)
            let batches = try LocalBatchSigningJournal.Store(directory: root).all()
            batchCount = batches.count
            guard let history = receiptHistory, let pending = publicationRows else { throw LocalBatchSigningJournal.Store.Failure.invalid }
            let counts = try LocalBatchSigningJournal.workbenchCounts(batches, history: history, pending: pending)
            queuedCount = counts.queued; batchReviewCount = counts.review
            let available = Set(vault.files.filter { $0.suffix == "ipa" && ["user-original", "server-original", "unclassified"].contains(vault.classification($0)) }.map(\.name))
            signingRows = try LocalBatchSigningJournal.workbenchRows(batches, history: history, pending: pending, available: available)
        } catch { batchCount = nil; queuedCount = nil; batchReviewCount = nil; signingRows = nil }
    }
}
