import SwiftUI

private struct LocalVersionInput: Equatable, Sendable {
    let url: URL
    let classification: String
    let identity: LocalFileDeletionApproval?
    var size: Int64 { identity.map { Int64(clamping: $0.size) } ?? 0 }
    static func file(_ url: URL, classification: String) -> Self {
        .init(url:url,classification:classification,identity:LocalFileDeletionApproval.capture(url))
    }
    var unchanged: Bool { identity?.unchanged == true }
}
private struct LocalVersionEntry: Identifiable, Sendable {
    let input: LocalVersionInput
    let bundleID: String?
    let title: String
    let version: String?
    let build: String?
    let unreadable: Bool
    var id: String { input.url.lastPathComponent }
    var versionLabel: String { version.map { "v" + $0 } ?? "版本未知" }
    var signed: Bool { ["user-signed","server-signed","server-external-signed","local-experimental-signed"].contains(input.classification) }
    var original: Bool { ["user-original","server-original"].contains(input.classification) }
    static func read(_ input: LocalVersionInput) -> Self {
        if input.unchanged, let inspection = try? ArchiveWorkbench.inspect(input.url), input.unchanged,
           let bundleID = ApplicationVersionCatalog.validBundleID(inspection.bundleID) {
            return .init(input:input,bundleID:bundleID,title:inspection.title ?? input.url.deletingPathExtension().lastPathComponent,version:inspection.version,build:inspection.build,unreadable:false)
        }
        return .init(input:input,bundleID:nil,title:input.url.lastPathComponent,version:nil,build:nil,unreadable:true)
    }
}
private struct LocalVersionRequest: Equatable, Sendable {
    let inputs: [LocalVersionInput]
    let revision: UUID
}

/// Read ZIP metadata off the main actor; no extraction to the file library,
/// no signing or modification, and no persistent claim about installed apps.
@MainActor struct LocalVersionLibrarySection: View {
    @ObservedObject var vault: DocumentVault
    @ObservedObject var client: MobileAPIClient
    let query: String
    let revision: UUID
    @ObservedObject private var installer = LocalDeviceInstaller.shared
    @State private var entries: [LocalVersionEntry] = []
    @State private var records: [LocalSignRecord] = []
    @State private var pendingRecords: [LocalSignRecord]?
    @State private var completedRequest: LocalVersionRequest?
    @State private var historyUnavailable = false
    @AppStorage("ipa.pinned-apps.v1") private var pinnedData = Data()
    @State private var pinError: String?
    private var pins: PinnedApplications { (try? PinnedApplications.decode(pinnedData)) ?? PinnedApplications() }
    private func togglePin(_ bundle: String) {
        do { var value = try PinnedApplications.decode(pinnedData); try value.toggle(bundle, scope: "local"); pinnedData = try JSONEncoder().encode(value); pinError = nil }
        catch { pinError = error.localizedDescription }
    }
    private var request: LocalVersionRequest {
        .init(inputs:vault.files.filter { $0.suffix == "ipa" }.map { LocalVersionInput.file($0.url,classification:vault.classification($0)) },revision:revision)
    }
    private var groups: [ApplicationVersionGroup<LocalVersionEntry>] {
        guard completedRequest == request else { return [] }
        let matching = ApplicationVersionCatalog.groups(entries,identity:{ $0.bundleID }).filter { group in
            group.items.contains { row in
                RecordSearch.matches(query, fields: [row.title,row.id,row.bundleID ?? "",row.version ?? "",row.build ?? ""])
            }
        }
        return pins.ordered(matching, scope: "local", bundle: { $0.bundleID })
    }
    var body: some View {
        Section("本机应用库") {
            if completedRequest != request { ProgressView("正在读取本机 IPA 元数据…") }
            else if groups.isEmpty { Label(query.isEmpty ? "尚未导入 IPA" : "没有匹配的应用",systemImage:"tray").foregroundStyle(.secondary) }
            if historyUnavailable { Text("签名历史暂不可读；原始文件保留。").font(.caption).foregroundStyle(.secondary) }
            ForEach(groups) { group in
                NavigationLink {
                    LocalVersionGroupView(vault:vault,client:client,group:group,records:records,pendingRecords:pendingRecords)
                } label: { groupLabel(group) }.contextMenu {
                    if let bundle = group.bundleID {
                        Button { togglePin(bundle) } label: { SignerActionLabel(title: pins.contains(bundle, scope: "local") ? "取消置顶" : "置顶应用", systemImage: "pin") }
                    }
                }
            }
            if let pinError { Text(pinError).font(.caption).foregroundStyle(.secondary) }
            if let snapshot = installer.catalog, snapshot.pairingID == installer.selected {
                Text("安装状态来自所选配对设备快照：" + snapshot.observedAt.formatted(date:.abbreviated,time:.shortened)).font(.caption).foregroundStyle(.secondary)
            } else { Text("尚未查询所选配对设备；不推断本机安装状态。").font(.caption).foregroundStyle(.secondary) }
        }.task(id:request) { await load(request) }
    }
    private func groupLabel(_ group: ApplicationVersionGroup<LocalVersionEntry>) -> some View {
        let evidence = DeviceVersionEvidence(snapshot:installer.catalog,selected:installer.selected,identities:Set(group.bundleID.map { [$0] } ?? []))
        return VStack(alignment:.leading,spacing:5) {
            SignerSettingsRow(title:group.representative.title,symbol:group.bundleID == nil ? "doc.badge.ellipsis" : "square.stack.3d.up",value:"\(group.items.count) 个文件",subtitle:group.bundleID ?? "元数据不可读取 · 独立文件")
            if pins.contains(group.bundleID, scope: "local") { Label("已置顶", systemImage: "pin.fill").font(.caption2).foregroundStyle(Color.accentColor) }
            if group.items.contains(where: { row in row.input.unchanged && row.signed && row.bundleID.map { evidence.hasNewerVersion(identity:$0,version:row.version,build:row.build) } == true }) {
                Label("本机库有较新签名版本",systemImage:"arrow.up.circle.fill").font(.caption2).foregroundStyle(Color.accentColor)
            }
            Text(evidence.summary).font(.caption2).foregroundStyle(.secondary).lineLimit(3)
        }
    }
    private func load(_ captured: LocalVersionRequest) async {
        if completedRequest == captured { return }
        do { records = try vault.signHistory().load(); pendingRecords = try vault.manualPublications().pending(); historyUnavailable = false }
        catch { records = []; pendingRecords = nil; historyUnavailable = true }
        let worker = Task.detached(priority:.utility) { () -> [LocalVersionEntry] in
            var output: [LocalVersionEntry] = []
            for item in captured.inputs {
                if Task.isCancelled { return [] }
                output.append(LocalVersionEntry.read(item))
            }
            return output
        }
        let result = await withTaskCancellationHandler(operation:{ await worker.value },onCancel:{ worker.cancel() })
        guard !Task.isCancelled, captured == request else { return }
        entries = result; completedRequest = captured
    }
}

/// Read each source once for the current version page; never infer a receipt
/// from a shared Bundle ID or treat historical metadata as verified file bytes.
@MainActor private struct LocalVersionChainSnapshot {
    static func read(vault: DocumentVault, outputNames: Set<String>) -> [String: LocalReceiptProjection.VersionChainSummary]? {
        let renewal = LocalRenewalWorkspace.shared
        renewal.reload()
        return LocalReceiptProjection.versionChainIndex(history: try? vault.signHistory().load(),
            pending: try? vault.manualPublications().pending(), installs: try? LocalDeviceInstaller.shared.recordedInstalls(),
            plans: renewal.plansReadable ? renewal.plans : nil, outputNames: outputNames)
    }
}
/// The same filter and count semantics are used in both local version pages.
/// Unrelated classifications and unresolved identity never become failures.
@MainActor private struct LocalVersionChainCoverage {
    typealias Filter = LocalReceiptProjection.VersionChainFilter
    static func state(_ row: LocalVersionEntry, index: [String: LocalReceiptProjection.VersionChainSummary]?) -> Filter {
        Filter.state(outputName: row.id, mainID: row.bundleID, classification: row.input.classification,
                     unchanged: row.input.unchanged, index: index)
    }
    static func counts(_ rows: [LocalVersionEntry], index: [String: LocalReceiptProjection.VersionChainSummary]?) -> [Filter: Int] {
        Dictionary(grouping: rows, by: { state($0, index: index) }).mapValues(\.count)
    }
}
@MainActor private struct LocalVersionCoverageView: View {
    let title: String
    let rows: [LocalVersionEntry]
    let index: [String: LocalReceiptProjection.VersionChainSummary]?
    var body: some View {
        let counts = LocalVersionChainCoverage.counts(rows, index: index)
        VStack(alignment: .leading, spacing: 4) {
            Text(title + " · \(rows.count) 个文件").font(.caption.bold())
            ForEach(LocalReceiptProjection.VersionChainFilter.allCases.filter { $0 != .all }) { state in
                LabeledContent(state.label, value: String(counts[state] ?? 0)).font(.caption)
            }
        }
    }
}
@MainActor private struct LocalVersionChainView: View {
    let row: LocalVersionEntry
    let index: [String: LocalReceiptProjection.VersionChainSummary]?
    @ObservedObject var vault: DocumentVault
    private func title(_ stage: LocalReceiptProjection.Stage) -> String {
        switch stage { case .signing: return "签名"; case .publication: return "入库"; case .installation: return "安装"; case .renewal: return "续期" }
    }
    var body: some View {
        if row.input.classification == "local-experimental-signed" {
            if row.input.unchanged, let summary = LocalReceiptProjection.VersionChainSummary.lookup(outputName: row.id,
                mainID: row.bundleID, classification: row.input.classification, index: index) {
                DisclosureGroup("关联操作链 · " + summary.statusDetail) {
                    ForEach(LocalReceiptProjection.Stage.allCases, id: \.self) { stage in
                        if let value = summary.stage(stage) {
                            LabeledContent(title(stage), value: value.count == 0 ? "无已读回执" : "\(value.count) 条 · 最新待核对 \(value.latestReviewIDs.count)")
                        } else { LabeledContent(title(stage), value: "不可读取或关联冲突") }
                    }
                    if !summary.unreadable.isEmpty { Text("部分来源不可读取；未计入已知异常。") .font(.caption).foregroundStyle(.orange) }
                    NavigationLink { LocalReceiptHistoryView(vault: vault, publication: summary.publication) } label: {
                        SignerActionLabel(title: "查看此版本完整操作链", systemImage: "clock.arrow.circlepath")
                    }
                    if summary.latestReviewCount > 0 {
                        NavigationLink { LocalReceiptHistoryView(vault: vault, publication: summary.publication, initialReview: true) } label: {
                            SignerActionLabel(title: "查看此版本最新异常", systemImage: "exclamationmark.circle")
                        }
                    }
                    Text("历史关联依据原签名记录与安装摘要，不代表当前文件字节、授权或设备状态已核对。") .font(.caption2).foregroundStyle(.secondary)
                }.font(.caption)
            } else {
                Text(index == nil ? "操作链来源暂不可读取" : "未确认此版本唯一签名回执或当前文件快照") .font(.caption).foregroundStyle(.orange)
            }
        }
    }
}

@MainActor private struct LocalVersionGroupView: View {
    @ObservedObject var vault: DocumentVault
    @ObservedObject var client: MobileAPIClient
    let group: ApplicationVersionGroup<LocalVersionEntry>
    let records: [LocalSignRecord]
    let pendingRecords: [LocalSignRecord]?
    @ObservedObject private var installer = LocalDeviceInstaller.shared
    @Environment(\.scenePhase) private var phase
    @State private var chainIndex: [String: LocalReceiptProjection.VersionChainSummary]?
    @State private var message: String?
    @State private var query = ""
    @State private var newerOnly = false
    @State private var receiptFilter = LocalReceiptProjection.VersionChainFilter.all
    private var visibleRows: [LocalVersionEntry] {
        group.items.filter { row in
            RecordSearch.matches(query, fields: [row.title,row.id,row.bundleID ?? "",row.version ?? "",row.build ?? ""]) &&
            (!newerOnly || (row.input.unchanged && row.signed && row.bundleID.map {
                evidence.hasNewerVersion(identity:$0,version:row.version,build:row.build)
            } == true)) && receiptFilter.matches(LocalVersionChainCoverage.state(row, index: chainIndex))
        }
    }
    private var evidence: DeviceVersionEvidence {
        .init(snapshot:installer.catalog,selected:installer.selected,identities:Set(group.bundleID.map { [$0] } ?? []))
    }
    var body: some View {
        List {
            Section {
                VStack(alignment:.leading,spacing:10) {
                    SignerSettingsRow(title:group.representative.title,symbol:"square.stack.3d.up",subtitle:group.bundleID ?? "元数据不可读取")
                    HStack(spacing:10) {
                        SignerMetric(title:"原始文件",value:String(group.items.filter(\.original).count))
                        SignerMetric(title:"签名归类",value:String(group.items.filter(\.signed).count))
                    }
                }.padding(12).signerHero().listRowBackground(Color.clear)
            }
            Section("配对设备版本") {
                Text(evidence.summary).font(.subheadline)
                if let date = evidence.observedAt { Text("快照时间："+date.formatted(date:.abbreviated,time:.shortened)).font(.caption).foregroundStyle(.secondary) }
                Button(signerTitle: "刷新设备快照") { Task { await refreshDevice() } }.disabled(installer.busy || installer.selected == nil)
                if let message { Text(message).font(.caption).foregroundStyle(.secondary) }
                Text("版本与 Build 比较只依据元数据，不代表二进制一致、授权有效或运行成功。") .font(.caption).foregroundStyle(.secondary)
            }
            Section("版本筛选") {
                Toggle("仅显示较新签名候选", isOn: $newerOnly)
                Picker("操作链筛选", selection: $receiptFilter) {
                    ForEach(LocalReceiptProjection.VersionChainFilter.allCases) { value in Text(value.label).tag(value) }
                }
                LabeledContent("匹配文件", value: "\(visibleRows.count) / \(group.items.count)")
                LocalVersionCoverageView(title: "当前应用全部文件", rows: group.items, index: chainIndex)
                LocalVersionCoverageView(title: "当前筛选", rows: visibleRows, index: chainIndex)
                Text("已记录不代表安装成功；无唯一关联、未知及非本机签名操作链不是失败。部分来源未知但已有明确待核对回执时仍归入待核对。") .font(.caption2).foregroundStyle(.secondary)
                if newerOnly || !query.isEmpty || receiptFilter != .all {
                    Button { newerOnly = false; query = ""; receiptFilter = .all } label: { SignerActionLabel(title: "清除筛选", systemImage: "xmark.circle") }
                }
                if visibleRows.isEmpty { Text("没有匹配版本；更新候选需要有效的配对设备快照。").font(.caption).foregroundStyle(.secondary) }
            }
            versionSection("原始版本",rows:visibleRows.filter(\.original))
            versionSection("签名归类与历史版本",rows:visibleRows.filter(\.signed))
            versionSection("未归类 / 无法读取",rows:visibleRows.filter { !$0.original && !$0.signed })
        }.navigationTitle("应用版本").searchable(text: $query, prompt: "文件、版本、Build、Bundle ID")
            .onAppear { reloadChain() }
            .refreshable { vault.refresh(); reloadChain() }
            .onChange(of: installer.records) { _ in reloadChain() }
            .onChange(of: phase) { value in if value == .active { reloadChain() } else { chainIndex = nil } }
    }
    @ViewBuilder private func versionSection(_ title:String, rows:[LocalVersionEntry]) -> some View {
        if !rows.isEmpty {
            Section(title) { ForEach(rows) { row in versionRow(row) } }
        }
    }
    private func versionRow(_ row:LocalVersionEntry) -> some View {
        VStack(alignment:.leading,spacing:8) {
            HStack {
                Text(row.versionLabel).font(.headline)
                Spacer()
                Text(row.build.map { "Build " + $0 } ?? "Build 未知").font(.caption).foregroundStyle(.secondary)
            }
            Text(row.id).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            Text(ServerSyncPolicy.classificationLabel(row.input.classification)+" · "+ByteCountFormatter.string(fromByteCount:row.input.size,countStyle:.file)).font(.caption2).foregroundStyle(.secondary)
            if let bundle = row.bundleID { Text(evidence.comparison(identity:bundle,version:row.version,build:row.build)).font(.caption).foregroundStyle(.secondary) }
            if row.unreadable { Text("无法安全读取元数据；不会按文件名推断应用身份。").font(.caption).foregroundStyle(.orange) }
            LocalVersionChainView(row: row, index: chainIndex, vault: vault)
            historyLabels(row)
            if row.input.unchanged, let file = vault.files.first(where:{ $0.url == row.input.url }), vault.classification(file) == row.input.classification {
                NavigationLink("文件详情 / 签名准备") { ArchiveDetailView(file:file,vault:vault,client:client,expectedFile:row.input.identity) }
                if !row.unreadable && vault.classification(file) == "local-experimental-signed" && file.name.hasSuffix(".experimental.ipa") {
                    if let pendingRecords, let bundle = row.bundleID,
                       let digest = LocalSignRecord.publishedDigest(outputName: file.name, mainID: bundle, history: records, pending: pendingRecords) {
                        NavigationLink("安装此历史签名产物") { LocalInstallView(vault:vault,initialArtifacts:[file.name:digest]) }
                    } else {
                        Text("未取得唯一完整签名回执；请在本机签名历史核对，或由文件详情重新审核。") .font(.caption).foregroundStyle(.secondary)
                    }
                }
                ShareLink(item:file.url) { Label("导出此 IPA",systemImage:"square.and.arrow.up") }
            } else { Text("文件已变化或移除；请返回并刷新应用库。").font(.caption).foregroundStyle(.orange) }
        }.padding(.vertical,5)
    }
    @ViewBuilder private func historyLabels(_ row:LocalVersionEntry) -> some View {
        // A filename relationship is historical metadata, not proof the current
        // file has the recorded bytes. Signing/installation independently verify.
        let outgoing = records.filter { $0.sourceName == row.id }.sorted { $0.created > $1.created }
        let incoming = records.filter { $0.outputName == row.id && $0.bundleIDs.first == row.bundleID }.sorted { $0.created > $1.created }
        if !outgoing.isEmpty || !incoming.isEmpty {
            DisclosureGroup("签名历史关联（未复核文件哈希）") {
                ForEach(Array(incoming.prefix(10))) { record in
                    NavigationLink { LocalSigningHistoryView(vault: vault, recordID: record.id) } label: { Text("原始："+record.sourceName).font(.caption) }
                    linkedHistory(record)
                }
                ForEach(Array(outgoing.prefix(10))) { record in
                    NavigationLink { LocalSigningHistoryView(vault: vault, recordID: record.id) } label: { Text("产物："+record.outputName+" · "+(record.bundleIDs.first ?? "未知身份")).font(.caption) }
                    linkedHistory(record)
                }
                if incoming.count > 10 || outgoing.count > 10 { Text("其余记录见本机签名历史。").font(.caption2) }
            }.font(.caption)
        }
    }
    @ViewBuilder private func linkedHistory(_ record: LocalSignRecord) -> some View {
        if let pendingRecords, LocalReceiptProjection.exactPublication(record, history: records, pending: pendingRecords) {
            NavigationLink { LocalReceiptHistoryView(vault: vault, publication: record) } label: {
                SignerActionLabel(title: "此签名产物的关联回执", systemImage: "clock.arrow.circlepath")
            }
            NavigationLink { LocalReceiptHistoryView(vault: vault, publication: record, initialReview: true) } label: {
                SignerActionLabel(title: "此产物最新异常回执", systemImage: "exclamationmark.circle")
            }
        }
    }
    private func reloadChain() {
        guard phase == .active else { chainIndex = nil; return }
        chainIndex = LocalVersionChainSnapshot.read(vault: vault, outputNames: Set(group.items.filter { $0.input.classification == "local-experimental-signed" }.map(\.id)))
    }
    private func refreshDevice() async {
        do { _ = try await installer.refreshCatalog(); message = installer.message }
        catch { message = "设备查询失败；已有快照保留，不作为实时安装证明。" }
    }
}

/// Focused, read-only version browser for one device application. It never
/// sends local artifacts to the server or treats version metadata as a receipt.
@MainActor struct LocalDeviceSignedVersionsView: View {
    @ObservedObject var vault: DocumentVault
    let pairingID: UUID
    let appID: String
    @ObservedObject private var installer = LocalDeviceInstaller.shared
    @Environment(\.scenePhase) private var phase
    @State private var chainIndex: [String: LocalReceiptProjection.VersionChainSummary]?
    @State private var revision = UUID()
    @State private var completedRequest: LocalVersionRequest?
    @State private var entries: [LocalVersionEntry] = []
    @State private var history: [LocalSignRecord] = []
    @State private var pending: [LocalSignRecord]?
    @State private var query = ""
    @State private var newerOnly = false
    @State private var receiptFilter = LocalReceiptProjection.VersionChainFilter.all
    private var evidence: DeviceVersionEvidence {
        .init(snapshot: installer.catalog, selected: installer.selected == pairingID ? pairingID : nil, identities: [appID])
    }
    private var app: LocalDeviceApplication? { evidence.exactApplication(identity: appID) }
    private var request: LocalVersionRequest {
        .init(inputs: app == nil ? [] : vault.files.filter { $0.suffix == "ipa" }.map {
            LocalVersionInput.file($0.url, classification: vault.classification($0))
        }, revision: revision)
    }
    private var matching: [LocalVersionEntry] {
        guard app != nil, completedRequest == request else { return [] }
        return entries.filter { $0.bundleID == appID && $0.signed && $0.input.unchanged }
    }
    private var rows: [LocalVersionEntry] {
        matching.filter { row in
            RecordSearch.matches(query, fields: [row.title, row.id, row.version ?? "", row.build ?? ""]) &&
            (!newerOnly || evidence.hasNewerVersion(identity: appID, version: row.version, build: row.build)) &&
            receiptFilter.matches(LocalVersionChainCoverage.state(row, index: chainIndex))
        }
    }
    var body: some View {
        List {
            if let app {
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        Label(app.name, systemImage: "square.stack.3d.up").font(.title2.bold())
                        Text(appID).font(.caption.monospaced()).foregroundStyle(.secondary)
                        Text(evidence.summary).font(.subheadline)
                        if let date = evidence.observedAt { Text("设备快照：" + date.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary) }
                        HStack(spacing: 12) {
                            SignerMetric(title: "本机签名版本", value: completedRequest == request ? String(matching.count) : "—")
                            SignerMetric(title: "较新候选", value: completedRequest == request ? String(matching.filter { evidence.hasNewerVersion(identity: appID, version: $0.version, build: $0.build) }.count) : "—")
                        }
                    }.padding(14).signerHero().listRowBackground(Color.clear)
                }
                Section("版本筛选") {
                    Toggle("仅显示较新签名候选", isOn: $newerOnly)
                    Picker("操作链筛选", selection: $receiptFilter) {
                        ForEach(LocalReceiptProjection.VersionChainFilter.allCases) { value in Text(value.label).tag(value) }
                    }
                    LabeledContent("匹配版本", value: "\(rows.count) / \(matching.count)")
                    if completedRequest == request {
                        LocalVersionCoverageView(title: "配对应用匹配版本", rows: matching, index: chainIndex)
                        LocalVersionCoverageView(title: "当前筛选", rows: rows, index: chainIndex)
                    } else { Text("版本范围仍在读取，回执覆盖未知。") .font(.caption).foregroundStyle(.secondary) }
                    Text("历史回执筛选不推断当前安装状态或授权；未知及非本机签名操作链不是失败。") .font(.caption2).foregroundStyle(.secondary)
                    if newerOnly || !query.isEmpty || receiptFilter != .all {
                        Button { newerOnly = false; query = ""; receiptFilter = .all } label: { SignerActionLabel(title: "清除版本筛选", systemImage: "xmark.circle") }
                    }
                    Text("仅比较相同 Bundle ID 的本机文件元数据与配对设备快照。较新不等于可以安装；安装仍由原引擎核对文件摘要、Team、设备与授权。") .font(.caption).foregroundStyle(.secondary)
                    if pending == nil, completedRequest == request { Text("签名或入库记录不可读；请先核对历史。") .font(.caption).foregroundStyle(.orange) }
                }
                Section("本机签名版本") {
                    if completedRequest != request { ProgressView("正在读取 IPA 元数据…") }
                    else if rows.isEmpty { Text("没有符合条件的本机签名版本").foregroundStyle(.secondary) }
                    ForEach(rows) { row in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(row.versionLabel + " · Build " + (row.build ?? "未知")).font(.headline)
                            Text(row.id).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                            Text(evidence.comparison(identity: appID, version: row.version, build: row.build)).font(.caption)
                            Text(ServerSyncPolicy.classificationLabel(row.input.classification) + " · " + ByteCountFormatter.string(fromByteCount: row.input.size, countStyle: .file)).font(.caption2).foregroundStyle(.secondary)
                            if let identity = row.input.identity, identity.unchanged,
                               let file = vault.files.first(where: { $0.url == identity.url }), vault.classification(file) == row.input.classification {
                                NavigationLink { ArchiveDetailView(file: file, vault: vault, expectedFile: identity) } label: {
                                    SignerActionLabel(title: "查看对应本机文件", systemImage: "folder")
                                }
                                Text("此入口对应当前文件快照，不表示历史签名摘要或 Apple 授权已核对。") .font(.caption2).foregroundStyle(.secondary)
                            } else { Text("文件已变化或移除，请刷新版本列表。").font(.caption).foregroundStyle(.orange) }
                            LocalVersionChainView(row: row, index: chainIndex, vault: vault)
                            if let pending, let digest = LocalSignRecord.publishedDigest(outputName: row.id, mainID: appID, history: history, pending: pending),
                               let record = history.first(where: { $0.outputName == row.id }), row.input.unchanged {
                                NavigationLink { LocalSigningHistoryView(vault: vault, recordID: record.id) } label: { SignerActionLabel(title: "签名历史与原摘要", systemImage: "signature") }
                                if LocalReceiptProjection.exactPublication(record, history: history, pending: pending) {
                                    NavigationLink { LocalReceiptHistoryView(vault: vault, publication: record) } label: {
                                        SignerActionLabel(title: "此签名产物的关联回执", systemImage: "clock.arrow.circlepath")
                                    }
                                    NavigationLink { LocalReceiptHistoryView(vault: vault, publication: record, initialReview: true) } label: {
                                        SignerActionLabel(title: "此产物最新异常回执", systemImage: "exclamationmark.circle")
                                    }
                                }
                                if row.input.classification == "local-experimental-signed", row.id.hasSuffix(".experimental.ipa"),
                                   let file = vault.files.first(where: { $0.url == row.input.url }), vault.classification(file) == row.input.classification {
                                    NavigationLink { LocalInstallView(vault: vault, initialArtifacts: [row.id: digest]) } label: { SignerActionLabel(title: "进入安装审核", systemImage: "arrow.down.app") }
                                }
                            } else {
                                Text("无唯一完整本机签名回执；不作为历史安装候选。") .font(.caption2).foregroundStyle(.secondary)
                            }
                        }.padding(.vertical, 4)
                    }
                }
            } else { Text("设备已切换，或应用不在当前唯一快照中；请返回重新选择。") .foregroundStyle(.secondary) }
        }.navigationTitle("本机签名版本")
            .searchable(text: $query, prompt: "文件、版本、Build")
            .onAppear { vault.refresh(); revision = UUID(); reloadChain() }
            .refreshable { vault.refresh(); revision = UUID(); reloadChain() }
            .onChange(of: installer.records) { _ in reloadChain() }
            .onChange(of: phase) { value in if value == .active { reloadChain() } else { chainIndex = nil } }
            .task(id: request) { await load(request) }
    }
    private func reloadChain() {
        guard phase == .active, app != nil else { chainIndex = nil; return }
        chainIndex = LocalVersionChainSnapshot.read(vault: vault, outputNames: Set(matching.filter { $0.input.classification == "local-experimental-signed" }.map(\.id)))
    }
    private func load(_ captured: LocalVersionRequest) async {
        guard app != nil, captured != completedRequest else { return }
        do { history = try vault.signHistory().load(); pending = try vault.manualPublications().pending() }
        catch { history = []; pending = nil }
        let worker = Task.detached(priority: .utility) { () -> [LocalVersionEntry] in
            var rows: [LocalVersionEntry] = []
            for input in captured.inputs {
                if Task.isCancelled { return [] }
                rows.append(LocalVersionEntry.read(input))
            }
            return rows
        }
        let loaded = await withTaskCancellationHandler(operation: { await worker.value }, onCancel: { worker.cancel() })
        guard !Task.isCancelled, app != nil, captured == request else { return }
        entries = loaded; completedRequest = captured; reloadChain()
    }
}
