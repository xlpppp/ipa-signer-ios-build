import SwiftUI
import UserNotifications

@MainActor
struct StandaloneWorkspaceView: View {
    @ObservedObject var client: MobileAPIClient
    @ObservedObject var vault: DocumentVault
    @ObservedObject var localDAV: LocalDAVServerController
    @ObservedObject var discovery: LocalDAVDiscoveryController
    @State private var query = ""
    private var apps: [VaultFile] { vault.files.filter { $0.suffix == "ipa" } }
    @State private var catalogRevision = UUID()
    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 15) {
                    HStack {
                        VStack(alignment: .leading, spacing: 5) {
                            Text("单机模式").font(.caption.weight(.medium)).foregroundStyle(Color.accentColor)
                            Text("应用工作台").font(.title2.bold())
                            Text("本机签名 · 无需 VPN").font(.subheadline).foregroundStyle(.secondary)
                        }
                        Spacer()
                        SignerIcon(symbol: "iphone", size: 52)
                    }
                    HStack(spacing: 10) {
                        SignerMetric(title: "本机 IPA", value: String(apps.count))
                        SignerMetric(title: "签名产物", value: String(apps.filter { vault.classification($0) == "local-experimental-signed" }.count))
                    }
                }.padding(18).signerHero().listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0)).listRowBackground(Color.clear)
            }
            Section("快捷操作") {
                NavigationLink { LocalTaskCenterView(vault: vault) } label: { SignerSettingsRow(title: "签名与安装工作台", symbol: "list.bullet.rectangle.portrait", color: .blue, subtitle: "批量签名 · 待核对 · 历史") }
                NavigationLink { LocalBatchSigningView(vault: vault) } label: { SignerSettingsRow(title: "批量本机签名", symbol: "square.stack.3d.up", color: .indigo) }
                NavigationLink { LocalFilesView(client: client, vault: vault) } label: { SignerSettingsRow(title: "导入 IPA / 本机文件", symbol: "square.and.arrow.down", color: .blue) }
                NavigationLink { PersonalTeamAccountView(vault: vault) } label: { SignerSettingsRow(title: "Apple 个人开发者账户", symbol: "person.crop.circle.badge.checkmark", subtitle: "免费证书签名") }
                NavigationLink { LocalFreeRenewalView(vault: vault) } label: { SignerSettingsRow(title: "应用续期", symbol: "calendar.badge.clock", color: .purple) }
                NavigationLink { LocalDeviceAppsView(vault:vault) } label: { SignerSettingsRow(title: "已安装应用", symbol: "square.grid.2x2", color: .indigo) }
            }
            LocalVersionLibrarySection(vault:vault,client:client,query:query,revision:catalogRevision)
        }.listStyle(.insetGrouped).searchable(text: $query, prompt: "搜索名称、Bundle ID、版本或文件")
            .onAppear { vault.refresh(); catalogRevision = UUID() }.refreshable { vault.refresh(); catalogRevision = UUID() }
    }
}

@MainActor
struct LocalSigningHistoryView: View {
    @ObservedObject var vault: DocumentVault
    @State private var records: [LocalSignRecord] = []
    @State private var focusedReceipt: LocalInstallRecord?
    @State private var focusedRecordID: UUID?
    init(vault: DocumentVault, receipt: LocalInstallRecord? = nil, recordID: UUID? = nil) {
        self.vault = vault; _focusedReceipt = State(initialValue: receipt); _focusedRecordID = State(initialValue: recordID)
    }
    @State private var installRecords: [LocalInstallRecord] = []
    @State private var pendingRecords: [LocalSignRecord]?
    @State private var query = ""
    @State private var artifactFilter = ""
    @State private var recoveringPublications = false
    @State private var recoverySummary: String?
    @State private var error: String?
    @State private var verifiedExports: [UUID: LocalFileDeletionApproval] = [:]
    @State private var checkingExport: UUID?
    @State private var exportMessage: String?
    private var visibleRecords: [LocalSignRecord] {
        records.reversed().filter { record in
            let present = vault.files.contains(where: { $0.name == record.outputName })
            let exactReceipt = focusedReceipt.map { receipt in
                PersonalInstallReference.matchesReceipt(publicationID: record.personalRecordID, receiptID: receipt.personalRecordID) &&
                LocalHistoryPolicy.matches(outputName: record.outputName, outputDigest: record.outputSHA256, bundleIDs: record.bundleIDs,
                                           artifactName: receipt.artifactName, artifactDigest: receipt.artifactSHA256, receiptIDs: receipt.bundleIDs)
            } ?? true
            return exactReceipt && (focusedRecordID == nil || focusedRecordID == record.id) && (artifactFilter.isEmpty || (artifactFilter == "present" ? present : !present)) &&
                RecordSearch.matches(query, fields: [record.sourceName, record.outputName, record.id.uuidString] + record.bundleIDs)
        }
    }
    private var scopedPublications: [LocalSignRecord] {
        ManualPublicationStore.recoveryScope(pendingRecords ?? [], recordID: focusedRecordID,
            receiptName: focusedReceipt?.artifactName, receiptDigest: focusedReceipt?.artifactSHA256,
            receiptComponents: focusedReceipt?.bundleIDs)
    }
    private var visiblePublications: [LocalSignRecord] {
        scopedPublications.filter { RecordSearch.matches(query, fields: [$0.sourceName, $0.outputName, $0.id.uuidString] + $0.bundleIDs) }
    }
    private func linkedReceipts(_ item: LocalSignRecord) -> [LocalInstallRecord] {
        installRecords.reversed().filter { receipt in
            PersonalInstallReference.matchesReceipt(publicationID: item.personalRecordID, receiptID: receipt.personalRecordID) &&
            LocalHistoryPolicy.matches(outputName: item.outputName, outputDigest: item.outputSHA256, bundleIDs: item.bundleIDs,
                                       artifactName: receipt.artifactName, artifactDigest: receipt.artifactSHA256, receiptIDs: receipt.bundleIDs)
        }
    }
    var body: some View {
        List {
            if let error { Text(error).foregroundStyle(.orange) }
            if let receipt = focusedReceipt {
                Section("安装回执关联") {
                    Text(receipt.artifactName).font(.headline)
                    Text("只显示产物名、完整 SHA-256 与组件一致的签名记录；不是实时安装验证。").font(.caption).foregroundStyle(.secondary)
                    Button(signerTitle: "显示全部签名历史") { focusedReceipt = nil; focusedRecordID = nil; query = ""; artifactFilter = "" }
                }
            }
            if focusedRecordID != nil {
                Section("指定签名记录") {
                    Text("仅显示所选批次的签名记录；未完成入库时可先恢复。") .font(.caption).foregroundStyle(.secondary)
                    Button(signerTitle: "查看全部签名历史") { focusedRecordID = nil; focusedReceipt = nil; query = ""; artifactFilter = "" }
                }
            }
            if let exportMessage { Text(exportMessage).font(.caption).foregroundStyle(.secondary) }
            Section("待恢复入库") {
                if pendingRecords == nil { Text("入库记录不可读取；未开始恢复。") .foregroundStyle(.secondary) }
                else if visiblePublications.isEmpty { Text("暂无匹配的待入库记录") .foregroundStyle(.secondary) }
                ForEach(visiblePublications) { item in
                    VStack(alignment: .leading, spacing: 4) {
                        Label(item.sourceName, systemImage: "tray.and.arrow.down").font(.subheadline.weight(.medium))
                        Text(item.outputName).font(.caption).foregroundStyle(.secondary)
                        Text(item.created.formatted(date: .abbreviated, time: .shortened)).font(.caption2)
                        Button(signerTitle: "仅恢复此项入库") { Task { await recoverPublications(only: item.id) } }.disabled(recoveringPublications)
                    }
                }
                Button(signerTitle: focusedRecordID == nil && focusedReceipt == nil ? "恢复全部待入库记录" : "恢复当前关联记录") { Task { await recoverPublications() } }
                    .disabled(recoveringPublications || scopedPublications.isEmpty)
            }
            if recoveringPublications { ProgressView("核对产物 SHA-256…") }
            if let recoverySummary { Text(recoverySummary).font(.caption).foregroundStyle(.secondary) }
            Picker("产物状态", selection: $artifactFilter) {
                Text("全部").tag(""); Text("文件存在").tag("present"); Text("文件缺失").tag("missing")
            }
            Text("显示 \(visibleRecords.count) / \(records.count) 条签名记录").font(.caption).foregroundStyle(.secondary)
            if visibleRecords.isEmpty { Text("暂无匹配的本机签名历史").foregroundStyle(.secondary) }
            ForEach(visibleRecords) { item in
                VStack(alignment: .leading, spacing: 7) {
                    Label(item.sourceName, systemImage: "app.badge.checkmark").font(.headline)
                    Text(item.bundleIDs.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                    Text(item.created.formatted(date: .abbreviated, time: .shortened)).font(.caption2)
                    Text("已生成签名产物 · 安装结果见独立历史").font(.caption.weight(.medium)).foregroundStyle(.orange)
                    if item.personalRecordID != nil { Label("个人开发证书", systemImage: "person.crop.circle.badge.checkmark").font(.caption).foregroundStyle(.secondary) }
                    if let digest = item.outputSHA256 {
                        Text("产物 SHA-256："+String(digest.prefix(12))+"…").font(.caption2.monospaced()).foregroundStyle(.secondary)
                    } else { Text("历史产物未绑定生成时哈希").font(.caption2).foregroundStyle(.secondary) }
                    if let expiry = item.profileExpiry { Text("描述文件到期 " + expiry.formatted(date: .abbreviated, time: .shortened)).font(.caption) }
                    NavigationLink { LocalReceiptHistoryView(vault: vault, publication: item) } label: { SignerActionLabel(title: "查看该签名产物完整操作链", systemImage: "link") }
                    let receipts = linkedReceipts(item)
                    if !receipts.isEmpty {
                        DisclosureGroup("关联安装历史 · \(receipts.count)") {
                            ForEach(receipts) { receipt in
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(receipt.state == .observed ? "历史安装已确认" : "历史安装未确认成功").font(.subheadline)
                                    Text(receipt.created.formatted(date: .abbreviated, time: .shortened) + " · …" + String(receipt.device.suffix(8))).font(.caption)
                                    NavigationLink { LocalInstallView(vault: vault, initialReceiptID: receipt.id) } label: { SignerActionLabel(title: "查看该次安装回执", systemImage: "doc.text.magnifyingglass") }
                                    Text("仅为历史回执，不代表当前仍已安装或可以启动。").font(.caption2).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    if let file = vault.files.first(where: { $0.name == item.outputName }) {
                        if let pendingRecords, let digest = item.publishedInstallDigest(history: records, pending: pendingRecords) {
                            NavigationLink { LocalInstallView(vault: vault, initialArtifacts: [file.name: digest]) } label: { SignerActionLabel(title: "核对并安装历史产物", systemImage: "iphone.and.arrow.forward") }
                        } else { Text("历史回执缺少唯一已入库的产物摘要；请先核对或恢复入库。") .font(.caption).foregroundStyle(.secondary) }
                        if let approval = verifiedExports[item.id], approval.url == file.url, approval.unchanged,
                           vault.classification(file) == "local-experimental-signed" {
                            NavigationLink { ArchiveDetailView(file: file, vault: vault, expectedFile: approval) } label: {
                                SignerActionLabel(title: "打开已核对产物详情", systemImage: "folder")
                            }
                            ShareLink(item: file.url) { Label("导出已核对 IPA", systemImage: "square.and.arrow.up") }
                        } else {
                            Button(signerTitle: checkingExport == item.id ? "正在核对产物…" : "核对原产物后查看 / 导出") { Task { await verifyExport(item) } }
                                .disabled(checkingExport != nil || pendingRecords.flatMap { item.publishedInstallDigest(history: records, pending: $0) } == nil)
                        }
                    } else { Text("产物已不在文件库；历史仍保留。").font(.caption).foregroundStyle(.secondary) }
                }.padding(.vertical, 4)
            }
        }.navigationTitle("本机签名历史").searchable(text: $query, prompt: "名称、Bundle ID 或记录 ID")
            .onAppear { reload() }.refreshable { reload() }
    }
    private func verifyExport(_ item: LocalSignRecord) async {
        guard checkingExport == nil else { return }
        verifiedExports[item.id] = nil; exportMessage = nil
        vault.refresh()
        guard let history = try? vault.signHistory().load(), let pending = try? vault.manualPublications().pending(),
              let expected = item.publishedInstallDigest(history: history, pending: pending),
              let file = vault.files.first(where: { $0.name == item.outputName }),
              vault.classification(file) == "local-experimental-signed" else { exportMessage = "签名回执或产物不可用。"; return }
        let url = file.url
        checkingExport = item.id; defer { checkingExport = nil }
        let approval = await Task.detached(priority: .utility) { () -> LocalFileDeletionApproval? in
            guard let snapshot = LocalFileDeletionApproval.capture(url),
                  let digest = try? PersonalSignRequest.digest(url), digest == expected, snapshot.unchanged else { return nil }
            return snapshot
        }.value
        vault.refresh()
        guard !Task.isCancelled, let approval, approval.unchanged,
              let latest = try? vault.signHistory().load(), let currentPending = try? vault.manualPublications().pending(),
              item.publishedInstallDigest(history: latest, pending: currentPending) == expected,
              let current = vault.files.first(where: { $0.url == url }), vault.classification(current) == "local-experimental-signed" else {
            exportMessage = "原产物摘要不一致或文件已变化，未提供历史详情或导出。"; return
        }
        verifiedExports[item.id] = approval; exportMessage = "原产物 SHA-256 已核对，可查看详情或导出当前文件。"
    }
    private func recoverPublications(only: UUID? = nil) async {
        guard !recoveringPublications else { return }
        // Capture the visible scope before the first suspension; changing the
        // search or focus must not broaden an in-progress recovery.
        let approved = scopedPublications.filter { only == nil || $0.id == only }
        guard !approved.isEmpty else { return }
        recoveringPublications = true; defer { recoveringPublications = false }
        do {
            let pending = try vault.manualPublications().pending().filter { focusedRecordID == nil || $0.id == focusedRecordID }
                .filter { approved.contains($0) }
            let root = vault.directory
            var restored = 0
            for record in pending {
                if Task.isCancelled { break }
                let url = root.appendingPathComponent(record.outputName)
                let approval = await Task.detached(priority: .utility) { () -> LocalFileDeletionApproval? in
                    guard let snapshot = LocalFileDeletionApproval.capture(url),
                          let digest = try? PersonalSignRequest.digest(url), digest == record.outputSHA256,
                          snapshot.unchanged else { return nil }
                    return snapshot
                }.value
                guard !Task.isCancelled, let approval, approval.unchanged,
                      let current = try? vault.manualPublications().pending(), current.contains(record) else { continue }
                do { try vault.finishManualPublication(record, file: url, approval: approval); restored += 1 }
                catch { /* Keep the pending checkpoint for another explicit review. */ }
            }
            recoverySummary = "已恢复 \(restored) 条；未恢复 \(approved.count - restored) 条。未重签、未安装。"
            reload()
        } catch { recoverySummary = "恢复记录不可读取，文件均保留。" }
    }
    private func reload() {
        vault.refresh(); records = []; installRecords = []; pendingRecords = nil; error = nil; verifiedExports = [:]
        pendingRecords = try? vault.manualPublications().pending()
        do { records = try vault.signHistory().load() }
        catch { self.error = "签名历史无法读取，原文件未删除。" }
        do { installRecords = try LocalDeviceInstaller.shared.recordedInstalls() }
        catch { self.error = "安装历史无法读取，签名记录仍保留。" }
    }
}

@MainActor
final class LocalRenewalWorkspace: ObservableObject {
    static let shared = LocalRenewalWorkspace()
    @Published private(set) var plans: [LocalRenewalPlan] = []
    @Published private(set) var plansReadable = false
    @Published private(set) var busy = false
    @Published var message: String?
    private var engine: LocalRenewalEngine?
    private var batchStore: LocalRenewalBatchStore?
    private var reminderTask: Task<Void,Never>?
    // Source-integrated provider; actual Apple/iOS behavior still requires validation.
    private var provider: LocalRenewalProvider? = LocalPersonalRenewalProvider()
    var connected: Bool { provider != nil }
    private init() {
        do {
            let dir = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            engine = LocalRenewalEngine(store: .init(file: dir.appendingPathComponent("LocalRenewal/plans.json")))
            batchStore = .init(file: dir.appendingPathComponent("LocalRenewal/batch-history.json"))
            reload()
            loadBatchHistory()
        } catch { message = "续期记录无法打开。" }
    }
    func attach(_ provider: LocalRenewalProvider) { self.provider = provider; reload(); scheduleBackground() }
    func reload() {
        guard let engine else { plansReadable = false; return }
        do {
            let loaded = try engine.store.load()
            guard Set(loaded.map(\.id)).count == loaded.count else { throw LocalRenewalError.invalidPlan }
            plans = loaded; plansReadable = true
        }
        catch { plansReadable = false; message = "续期记录无法读取；原记录已保留。" }
    }
    func enroll(_ record: PersonalProvisionRecord, automatic: Bool, leadHours: Int) async {
        guard !busy, let engine else { return }
        do {
            guard let device = record.deviceID, let remap = record.remap,
                  record.installReference != nil, try PersonalProvisionRecord.load(record.id) == record else { throw LocalRenewalError.invalidPlan }
            var plan = try LocalRenewalPlan.make(accountAlias:record.accountAlias,sourceName:record.sourceName,
                sourceSHA256:record.sourceSHA256,bundleIDs:record.targetIDs,automatic:automatic,leadHours:leadHours)
            plan.personal = .init(teamID:record.team,deviceID:device,remap:remap,initialArtifactID:record.id,initialArtifactSHA256:record.outputSHA256)
            let enrolled = try engine.enrollInitial(plan); reload()
            await refresh(enrolled)
        } catch { message = error.localizedDescription }
    }
    /// Rebind only a known, already published personal IPA. Saving this choice
    /// does not install, contact Apple, reset history or enable automation.
    func rebindInitial(_ plan: LocalRenewalPlan, publication: LocalSignRecord, vault: DocumentVault) async -> Bool {
        guard !busy, let engine, plan.canRebindInitialArtifact, let old = plan.personal else { return false }
        busy = true; defer { busy = false; reload(); scheduleBackground() }
        do {
            try checkCurrent(plan, engine: engine)
            let history = try vault.signHistory().load(), pending = try vault.manualPublications().pending()
            guard LocalSignRecord.initialReplacementCandidates(sourceName: plan.sourceName, sourceDigest: plan.sourceSHA256,
                     bundleIDs: plan.bundleIDs, history: history, pending: pending).contains(publication) else { throw LocalRenewalError.invalidPlan }
            let record = try PersonalProvisionRecord.load(publication.id)
            guard record.accountAlias == plan.accountAlias, record.team == old.teamID, record.deviceID == old.deviceID,
                  record.remap == old.remap, record.sourceName == plan.sourceName, record.sourceSHA256 == plan.sourceSHA256,
                  record.targetIDs == plan.bundleIDs, record.earliestExpiry > Date(),
                  let reference = record.installReference, reference.outputName == publication.outputName,
                  reference.digest == publication.outputSHA256 else { throw LocalRenewalError.invalidPlan }
            vault.refresh()
            guard let source = vault.files.first(where: { $0.name == plan.sourceName }),
                  ["user-original", "unclassified", "server-original"].contains(vault.classification(source)),
                  let output = vault.files.first(where: { $0.name == reference.outputName }),
                  vault.classification(output) == "local-experimental-signed",
                  let sourceSnapshot = LocalFileDeletionApproval.capture(source.url),
                  let outputSnapshot = LocalFileDeletionApproval.capture(output.url) else { throw LocalRenewalError.invalidPlan }
            let digests = try await Task.detached(priority: .userInitiated) {
                (try PersonalSignRequest.digest(sourceSnapshot.url), try PersonalSignRequest.digest(outputSnapshot.url))
            }.value
            try Task.checkCancellation()
            guard sourceSnapshot.unchanged, outputSnapshot.unchanged, digests.0 == plan.sourceSHA256, digests.1 == reference.digest,
                  try PersonalProvisionRecord.load(record.id) == record, record.earliestExpiry > Date(),
                  ["user-original", "unclassified", "server-original"].contains(vault.classification(source)),
                  vault.classification(output) == "local-experimental-signed" else { throw LocalRenewalError.invalidReceipt }
            let latestHistory = try vault.signHistory().load(), latestPending = try vault.manualPublications().pending()
            guard LocalSignRecord.initialReplacementCandidates(sourceName: plan.sourceName, sourceDigest: plan.sourceSHA256,
                     bundleIDs: plan.bundleIDs, history: latestHistory, pending: latestPending).contains(publication) else { throw LocalRenewalError.invalidPlan }
            _ = try engine.rebindInitial(plan, artifactID: reference.id, digest: reference.digest)
            message = "已重新绑定所选签名产物；策略及历史保留，尚未安装。"
            return true
        } catch { message = "未更改计划：所选产物、原件、授权记录或计划已变化／不可用。请刷新核对。"; return false }
    }
    /// Adopt an actual previously observed install, including explicit source
    /// replacement after an update. Never install or request a certificate here.
    func adoptInstalled(appID: String, expectedRecord: UUID, vault: DocumentVault,
                        automatic: Bool, allowSourceUpdate: Bool) async {
        guard !busy, let engine else { return }
        busy = true; defer { busy = false; reload(); scheduleBackground() }
        message = "正在核对当前设备应用及授权…"
        do {
            let installer = LocalDeviceInstaller.shared
            let catalog = try await installer.refreshCatalog()
            guard let app = catalog.apps.first(where:{$0.id == appID}),
                  let installed = catalog.matchedReceipt(for:app,records:installer.records), installed.id == expectedRecord,
                  let id = installed.personalRecordID else { throw LocalRenewalError.invalidReceipt }
            let record = try PersonalProvisionRecord.load(id)
            guard let device = record.deviceID, let remap = record.remap else { throw LocalRenewalError.invalidPlan }
            vault.refresh()
            guard let source = vault.files.first(where:{$0.name == record.sourceName}),
                  ["user-original","unclassified","server-original"].contains(vault.classification(source)) else { throw LocalRenewalError.invalidPlan }
            let sourceURL = source.url
            let digest = try await Task.detached(priority:.userInitiated) { try PersonalSignRequest.digest(sourceURL) }.value
            guard digest == record.sourceSHA256, installer.selected == catalog.pairingID else { throw LocalRenewalError.invalidReceipt }
            // A later install may have changed state during the source hash read.
            guard !installer.busy, installer.catalog == catalog, catalog.matchedReceipt(for:app,records:installer.records)?.id == expectedRecord else { throw LocalRenewalError.invalidReceipt }
            var plan = try LocalRenewalPlan.make(accountAlias:record.accountAlias,sourceName:record.sourceName,
                sourceSHA256:record.sourceSHA256,bundleIDs:record.targetIDs,automatic:automatic,leadHours:48)
            plan.personal = .init(teamID:record.team,deviceID:device,remap:remap,initialArtifactID:record.id,initialArtifactSHA256:record.outputSHA256)
            guard case .installed(let receipt) = try LocalPersonalRenewalProvider.receipt(installed,plan:plan,operationID:installed.id) else { throw LocalRenewalError.invalidReceipt }
            _ = try engine.enrollObserved(plan,receipt:receipt,allowSourceUpdate:allowSourceUpdate,preserveExistingPolicy:true)
            message = "已纳入续期管理；没有再次安装或申请 Apple 授权。"
        } catch { message = "不能纳入续期：设备回执、原始 IPA 或既有续期身份不匹配，记录均保留。" }
    }
    private func checkCurrent(_ plan: LocalRenewalPlan, engine: LocalRenewalEngine) throws {
        guard try engine.store.load().contains(plan) else { throw LocalRenewalError.invalidPlan }
    }
    func acknowledge(_ plan: LocalRenewalPlan) {
        guard !busy, let engine else { return }
        do {
            try checkCurrent(plan, engine: engine)
            guard let operation = plan.pendingOperation else { throw LocalRenewalError.missingPlan }
            try LocalDeviceInstaller.shared.acknowledgeRenewalReview(plan, operationID: operation)
            try engine.acknowledgeUncertain(plan.id); reload(); scheduleBackground()
            message = "已保留原记录并暂停自动续期；没有修改已确认的有效期。"
        } catch { message = error.localizedDescription }
    }
    func resumeAuthentication(accountAlias: String, expectedPlan: LocalRenewalPlan? = nil) {
        guard !busy, let engine, !SideSignAccountService.shared.busy else { return }
        do {
            let teams = SideSignAccountService.shared.verifiedTeams(for: accountAlias)
            let count = try engine.resumeAuthentication(accountAlias: accountAlias, verifiedTeams: teams, expectedPlan: expectedPlan)
            reload(); scheduleBackground()
            message = "已解除 \(count) 个认证暂停计划；原有效期和自动策略保留。"
        } catch { message = error.localizedDescription }
    }
    func configure(_ plan: LocalRenewalPlan, automatic: Bool, leadHours: Int) {
        guard !busy, let engine else { return }
        do { try checkCurrent(plan, engine: engine); try engine.configure(plan.id, automatic: automatic, leadHours: leadHours); reload(); scheduleBackground() }
        catch { message = error.localizedDescription }
    }
    func refresh(_ plan: LocalRenewalPlan) async {
        guard !busy, let engine, plan.personal != nil else { return }
        busy = true; defer { busy = false; reload(); scheduleBackground() }
        do {
            try checkCurrent(plan, engine: engine)
            if plan.pendingOperation != nil { try await engine.reconcile(plan.id, provider: provider) }
            else { try await engine.refresh(plan.id, provider: provider) }
            if plan.requiresInitialArtifact, let latest = try engine.store.load().first(where: { $0.id == plan.id }), latest.installedExpiry == nil {
                message = "首次安装尚未确认；仅处理指定签名产物，不会申请新授权。请核对原 IPA、已签名文件及配对设备。"
            } else { message = "续期操作已处理，请查看实际安装回执与期限。" }
        } catch { message = error.localizedDescription }
    }
    @Published private(set) var batchResults: [UUID:String] = [:]
    @Published private(set) var batchOperationIDs: [UUID:UUID] = [:]
    @Published private(set) var batchApprovedPlans: [LocalRenewalBatchIdentity] = []
    @Published private(set) var batchStartedAt: Date?
    @Published private(set) var batchFinishedAt: Date?
    @Published private(set) var batchSnapshotID: UUID?
    @Published private(set) var batchHistory: [LocalRenewalBatchSnapshot] = []
    @Published private(set) var batchHistoryMessage: String?
    var batchRows: [LocalRenewalBatchRow] {
        LocalRenewalBatchRow.rows(identities: batchApprovedPlans, results: batchResults, activeID: batchActivePlanID, running: batchRunning, operationIDs: batchOperationIDs)
    }
    private func loadBatchHistory() {
        guard let batchStore else { return }
        do {
            batchHistory = try batchStore.load(); batchHistoryMessage = nil
            showBatch(batchHistory.first?.id)
        } catch { batchHistoryMessage = "批次历史不可读取，原记录保留；请查看续期尝试及安装历史。" }
    }
    func showBatch(_ id: UUID?) {
        guard !batchRunning else { return }
        guard let id else { clearBatchResults(); return }
        guard let snapshot = batchHistory.first(where: { $0.id == id }) else { return }
        batchSnapshotID = snapshot.id; batchApprovedPlans = snapshot.approved; batchResults = snapshot.results
        batchOperationIDs = snapshot.operationIDs ?? [:]
        batchStartedAt = snapshot.startedAt; batchFinishedAt = snapshot.finishedAt
        batchTotal = snapshot.approved.count; batchActivePlanID = nil
    }
    /// Export only a freshly read, unchanged, selected persisted snapshot.
    /// Never export the mutable in-flight batch or write back to its journal.
    func selectedBatchReport() throws -> String {
        guard !batchRunning, let batchStore, let id = batchSnapshotID else { throw LocalRenewalError.invalidPlan }
        let displayed = batchHistory.filter { $0.id == id }
        let persisted = try batchStore.load().filter { $0.id == id }
        guard displayed.count == 1, persisted == displayed, let snapshot = persisted.first,
              snapshot.approved == batchApprovedPlans, snapshot.results == batchResults,
              (snapshot.operationIDs ?? [:]) == batchOperationIDs,
              snapshot.startedAt == batchStartedAt, snapshot.finishedAt == batchFinishedAt else { throw LocalRenewalError.invalidPlan }
        return try snapshot.redactedReport()
    }
    private func persistBatch() {
        guard let batchStore, let id = batchSnapshotID, let startedAt = batchStartedAt else {
            batchHistoryMessage = "批次历史未保存；原续期与安装记录不受影响。"; return
        }
        do {
            batchHistory = try batchStore.record(.init(id: id, startedAt: startedAt, finishedAt: batchFinishedAt,
                approved: batchApprovedPlans, results: batchResults, operationIDs: batchOperationIDs))
            batchHistoryMessage = nil
        } catch { batchHistoryMessage = "批次历史保存失败；当前结果仍显示，原续期与安装记录不受影响。" }
    }
    func clearBatchResults() {
        guard !batchRunning else { return }
        batchApprovedPlans = []; batchResults = [:]; batchOperationIDs = [:]; batchStartedAt = nil; batchFinishedAt = nil
        batchSnapshotID = nil; batchTotal = 0; batchActivePlanID = nil
    }
    @Published private(set) var batchActivePlanID: UUID?
    @Published private(set) var batchTotal = 0
    @Published private(set) var batchRunning = false
    @Published private(set) var batchStopRequested = false
    func stopBatch() { if batchRunning { batchStopRequested = true } }
    func refreshSelected(_ approved: [LocalRenewalPlan]) async {
        let ids = Set(approved.map(\.id))
        guard !busy, let engine, !ids.isEmpty, ids.count == approved.count else { return }
        busy = true; batchRunning = true; batchStopRequested = false; batchResults = [:]; batchOperationIDs = [:]
        batchApprovedPlans = approved.map(LocalRenewalBatchIdentity.init); batchStartedAt = Date()
        batchSnapshotID = UUID(); batchFinishedAt = nil
        batchActivePlanID = nil; batchTotal = ids.count; message = "正在逐项处理所选应用…"
        persistBatch()
        defer {
            batchFinishedAt = Date(); persistBatch()
            busy = false; batchRunning = false; batchActivePlanID = nil; reload(); scheduleBackground()
        }
        do {
            batchResults = try await engine.refreshSelected(Array(ids),provider:provider,approved:approved,shouldStop:{ self.batchStopRequested }, onOperation: { planID, operationID in
                self.batchOperationIDs[planID] = operationID
                self.persistBatch()
            }, onProgress: { results, activeID in
                let changed = self.batchResults != results
                self.batchResults = results
                self.batchActivePlanID = activeID
                if changed { self.persistBatch() }
                if activeID == nil { self.reload() }
            })
            let confirmed = batchResults.values.filter{$0 == "已确认安装"}.count
            message = "\(batchStopRequested ? "批量已停止" : "批量处理完成")：\(confirmed)/\(ids.count) 已确认安装，其余见逐项结果。"
        } catch { message = error.localizedDescription }
    }
    func refreshDue() async -> Bool {
        guard !busy, let engine, let provider else { return false }
        busy = true; defer { busy = false; reload(); scheduleBackground() }
        do { try await engine.refreshDue(provider: provider); return true }
        catch { message = error.localizedDescription; return false }
    }
    func scheduleBackground() {
        guard plansReadable else { reminderTask?.cancel(); return }
        // Registration is in IPASignerMobileApp. Only schedule when an actual
        // provider and a confirmed installed-app expiry are available.
        let blocked = Set(plans.filter { $0.pendingOperation != nil || $0.retryAfter == .distantFuture }.map(\.accountAlias))
        LocalRenewalBackground.schedule(connected ? plans.filter { $0.personal != nil && !blocked.contains($0.accountAlias) }.compactMap(\.nextDue).min() : nil)
        updateReminders()
    }
    private func updateReminders() {
        reminderTask?.cancel()
        guard plansReadable else { return }
        let snapshot = plans
        reminderTask = Task { @MainActor in
            let center = UNUserNotificationCenter.current()
            let settings = await center.notificationSettings()
            guard !Task.isCancelled, [.authorized,.provisional,.ephemeral].contains(settings.authorizationStatus) else { return }
            for plan in snapshot {
                guard !Task.isCancelled else { return }
                let identifier = "local.renewal." + plan.id.uuidString
                // Preserve previously scheduled notifications for migrated plans
                // until the user explicitly chooses a reminder preference.
                guard let enabled = plan.remindersEnabled else { continue }
                guard enabled, let expiry = plan.installedExpiry, expiry > Date() else {
                    center.removePendingNotificationRequests(withIdentifiers:[identifier]); continue
                }
                let lead = expiry.addingTimeInterval(-Double(plan.leadHours)*3600)
                // When already within the lead window, schedule at expiry rather
                // than repeatedly emitting an immediate notification on reload.
                let fire = lead > Date() ? lead : expiry
                let content = UNMutableNotificationContent(); content.title = "IPA Signer"; content.body = "免费开发签名即将到期，请打开应用确认续期状态。"
                let components = Calendar.current.dateComponents([.year,.month,.day,.hour,.minute,.second],from:fire)
                do { try await center.add(UNNotificationRequest(identifier:identifier,content:content,trigger:UNCalendarNotificationTrigger(dateMatching:components,repeats:false))) }
                catch { if !Task.isCancelled { self.message = "到期提醒调度失败；续期记录仍保留。" } }
            }
        }
    }
    func reminder(for plan: LocalRenewalPlan) async {
        guard !busy, let engine, plan.installedExpiry != nil else { message = "尚未取得真实安装有效期，不能安排到期提醒。"; return }
        do {
            let enabled = plan.remindersEnabled != true
            if enabled {
                guard try await UNUserNotificationCenter.current().requestAuthorization(options:[.alert,.sound]) else { message = "通知权限未授权。"; return }
            }
            guard !busy else { throw LocalRenewalError.busy }
            try checkCurrent(plan, engine: engine)
            try engine.configureReminder(plan.id,enabled:enabled); reload(); updateReminders()
            message = enabled ? "已保存到期提醒设置，后续按已确认的新期限更新。" : "已关闭该应用的到期提醒。"
        } catch { message = error.localizedDescription }
    }
}

@MainActor
struct LocalFreeRenewalView: View {
    @ObservedObject var vault: DocumentVault
    @ObservedObject private var model = LocalRenewalWorkspace.shared
    @ObservedObject private var installer = LocalDeviceInstaller.shared
    @State private var reviewPlan: LocalRenewalPlan?
    @State private var showReview = false
    @State private var selectedPlans = Set<UUID>()
    @State private var confirmBatch = false
    @State private var singlePlan: LocalRenewalPlan?
    @State private var confirmSingle = false
    @State private var accountFilter = ""
    @State private var dueOnly = false
    @State private var query = ""
    @State private var statusFilter = ""
    @State private var focusedPlanID: UUID?
    @State private var focusedAttemptID: UUID?
    @State private var batchFilter = LocalRenewalBatchRow.Category.all
    @State private var batchQuery = ""
    @State private var batchExport: String?
    @State private var batchExportMessage: String?
    @State private var approvedPlans: [LocalRenewalPlan] = []
    @Environment(\.scenePhase) private var phase
    @State private var viewActive = false
    @State private var renewalSignHistory: [LocalSignRecord]? = nil
    @State private var renewalInstallHistory: [LocalInstallRecord]? = nil
    @State private var renewalPublications: LocalReceiptProjection.PublicationIndex?
    init(vault: DocumentVault, focusID: UUID? = nil, attemptID: UUID? = nil) {
        self.vault = vault; _focusedPlanID = State(initialValue: focusID); _focusedAttemptID = State(initialValue: attemptID)
    }
    private var shownBatchRows: [LocalRenewalBatchRow] {
        model.batchRows.filter { row in
            (batchFilter == .all || row.category == batchFilter) &&
            RecordSearch.matches(batchQuery, fields: [row.plan.sourceName, row.plan.accountAlias, row.id.uuidString, row.operationID?.uuidString ?? "", row.title] + row.plan.bundleIDs)
        }
    }
    private func focusBatch(_ row: LocalRenewalBatchRow, plan: LocalRenewalPlan) {
        invalidateApprovals(); selectedPlans.removeAll(); focusedPlanID = plan.id
        focusedAttemptID = row.recordedAttempt(in: model.plans)?.id
        accountFilter = ""; dueOnly = false; statusFilter = ""; query = ""
    }
    private var focusedAttempt: (LocalRenewalPlan, LocalRenewalAttempt)? {
        guard model.plansReadable, let planID = focusedPlanID, let attemptID = focusedAttemptID else { return nil }
        let plans = model.plans.filter { $0.id == planID }
        guard plans.count == 1, let plan = plans.first else { return nil }
        let attempts = plan.attempts.filter { $0.id == attemptID }
        guard Set(model.plans.map(\.id)).count == model.plans.count,
              model.plans.flatMap(\.attempts).filter({ $0.id == attemptID }).count == 1,
              attempts.count == 1, let attempt = attempts.first else { return nil }
        return (plan, attempt)
    }

    private func status(_ plan: LocalRenewalPlan, at now: Date = Date()) -> LocalRenewalStatus {
        .classify(bound: plan.personal != nil, pending: plan.pendingOperation != nil,
                  authenticationPaused: plan.retryAfter == .distantFuture,
                  sourceChanged: plan.requiresSourceUpdate,
                  expiry: plan.installedExpiry, leadHours: plan.leadHours, now: now)
    }
    private var visiblePlans: [LocalRenewalPlan] {
        guard model.plansReadable else { return [] }
        let now = Date()
        return model.plans.filter { plan in
            (focusedPlanID == nil || plan.id == focusedPlanID) &&
            (accountFilter.isEmpty || plan.accountAlias == accountFilter) &&
            (!dueOnly || plan.requiresAttention(at: now)) &&
            (statusFilter.isEmpty || status(plan, at: now).rawValue == statusFilter) &&
            RecordSearch.matches(query, fields: [plan.sourceName, plan.accountAlias, plan.id.uuidString, plan.pendingOperation?.uuidString ?? "", status(plan, at: now).title] + plan.bundleIDs)
        }.sorted { a,b in
            let x = status(a, at: now).rank, y = status(b, at: now).rank
            if x != y { return x < y }
            if a.installedExpiry != b.installedExpiry { return (a.installedExpiry ?? .distantFuture) < (b.installedExpiry ?? .distantFuture) }
            return a.id.uuidString < b.id.uuidString
        }
    }
    private var eligibleIDs: Set<UUID> { Set(visiblePlans.filter { $0.personal != nil }.map(\.id)) }
    private func linkedInstall(_ attempt: LocalRenewalAttempt, plan: LocalRenewalPlan) -> LocalInstallRecord? {
        guard model.plansReadable, let records = renewalInstallHistory, plan.attempts.contains(attempt),
              let record = try? LocalInstallRecord.renewalRecord(operationID: attempt.id, device: plan.personal?.deviceID,
                  team: plan.personal?.teamID, bundleIDs: plan.bundleIDs, records: records),
              let id = record.personalRecordID, let publication = renewalPublications?.exact(id),
              LocalReceiptProjection.exactRenewalPlan(for: record, publication: publication, plans: model.plans) == plan
        else { return nil }
        return record
    }
    private func reloadRenewalHistory() {
        renewalSignHistory = try? vault.signHistory().load()
        renewalInstallHistory = try? installer.recordedInstalls()
        renewalPublications = nil
        if let history = renewalSignHistory, let pending = try? vault.manualPublications().pending() {
            renewalPublications = LocalReceiptProjection.PublicationIndex(history: history, pending: pending)
        }
    }
    @ViewBuilder private func attemptRow(_ attempt: LocalRenewalAttempt, plan: LocalRenewalPlan) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(attempt.state.displayTitle).font(.subheadline)
            Text(attempt.startedAt.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
            if let ended = attempt.finishedAt { Text("结束：" + ended.formatted(date: .abbreviated, time: .shortened)).font(.caption) }
            Text("操作 ID：" + attempt.id.uuidString).font(.caption2.monospaced()).textSelection(.enabled)
            if attempt.id == plan.pendingOperation { Label("当前待核对操作", systemImage: "exclamationmark.circle").font(.caption).foregroundStyle(.orange) }
            if let receipt = linkedInstall(attempt, plan: plan) {
                NavigationLink { LocalInstallView(vault: vault, initialReceiptID: receipt.id) } label: { SignerActionLabel(title: "查看该次设备安装回执", systemImage: "iphone.and.arrow.forward") }
                NavigationLink { LocalReceiptHistoryView(vault: vault, origin: .renewal(planID: plan.id, attempt: attempt)) } label: { SignerActionLabel(title: "查看该次续期产物操作链", systemImage: "link") }
            } else if renewalInstallHistory == nil {
                Text("设备安装历史不可读取；未推定回执。") .font(.caption).foregroundStyle(.orange)
            } else {
                Text("没有可唯一核对的安装回执，请查看原操作记录。").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
    @ViewBuilder private func sourceHistory(name: String, digest: String, binding: LocalPersonalRenewalBinding?, bundleIDs: [String]) -> some View {
        Text(name).font(.subheadline)
        Text("原始 SHA-256：" + digest).font(.caption2.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
        if let binding {
            if let history = renewalSignHistory {
                if let record = LocalSignRecord.renewalPublication(id: binding.initialArtifactID, sourceName: name, sourceDigest: digest,
                    bundleIDs: bundleIDs, artifactDigest: binding.initialArtifactSHA256, history: history) {
                    NavigationLink { LocalSigningHistoryView(vault: vault, recordID: record.id) } label: { SignerActionLabel(title: "查看对应签名与安装历史", systemImage: "doc.text.magnifyingglass") }
                    Text("历史签名记录不代表文件仍存在或设备仍已安装。") .font(.caption2).foregroundStyle(.secondary)
                } else { Text("未找到唯一匹配的个人签名记录，保留原续期源记录。") .font(.caption).foregroundStyle(.orange) }
            } else { Text("本机签名历史不可读取；未推定关联。") .font(.caption).foregroundStyle(.orange) }
        } else { Text("旧计划未绑定签名记录。") .font(.caption).foregroundStyle(.secondary) }
    }
    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 12) {
                    Label("PERSONAL TEAM", systemImage: "calendar.badge.clock").font(.caption.weight(.semibold)).tracking(1.4)
                    Text("免费证书续期").font(.title2.bold())
                    Text(model.plansReadable ? "\(model.plans.count) 个应用计划 · \(model.plans.filter(\.automatic).count) 个启用自动策略" : "续期记录不可读取").font(.subheadline)
                    Text(model.connected ? "已接通续期提供方" : "授权及安装引擎待集成 · 当前不会实际刷新应用").font(.caption).foregroundStyle(.secondary)
                }.padding(20).foregroundStyle(.primary).frame(maxWidth: .infinity, alignment: .leading)
                    .signerHero()
                    .listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 8, trailing: 0)).listRowBackground(Color.clear)
            }
            if focusedAttemptID != nil {
                Section("指定续期操作") {
                    if let (plan, attempt) = focusedAttempt {
                        Text(plan.sourceName).font(.headline)
                        attemptRow(attempt, plan: plan)
                        if plan.pendingAttemptID(in: model.plans) == attempt.id {
                            Button(signerTitle: "核对此次待确认续期") { singlePlan = plan; confirmSingle = true }
                                .disabled(model.busy || !model.connected || plan.personal == nil || phase != .active)
                            Button(signerTitle: "已人工核对，暂停并保留记录") { reviewPlan = plan; showReview = true }
                                .disabled(model.busy || phase != .active)
                        }
                        Text("历史回执仅供核对，不代表设备当前状态。") .font(.caption).foregroundStyle(.secondary)
                    } else { Text("指定操作不存在、不可读取或身份冲突。") .font(.caption).foregroundStyle(.orange) }
                    Button(signerTitle: "关闭操作定位") { focusedAttemptID = nil }
                }
            }
            Section("首次安装") {
                NavigationLink { PersonalTeamAccountView(vault:vault) } label: { SignerActionLabel(title: "从个人签名结果加入续期管理", systemImage: "person.crop.circle.badge.checkmark") }
                Text("首次安装只处理已选签名记录及其摘要，确认设备安装后才启用自动续期。已有安装请采用实际回执，保留旧计划。") .font(.caption).foregroundStyle(.secondary)
            }
            Section("筛选计划") {
                if let focusedPlanID {
                    Label("已定位指定续期计划", systemImage: "scope").font(.caption.weight(.medium))
                    if model.plansReadable && !model.plans.contains(where: { $0.id == focusedPlanID }) {
                        Text("该计划已不存在；未自动切换至其它计划。") .font(.caption).foregroundStyle(.orange)
                    }
                    Button(signerTitle: "显示全部续期计划") { self.focusedPlanID = nil; focusedAttemptID = nil }
                }
                Picker("状态", selection: $statusFilter) {
                    Text("全部状态").tag("")
                    ForEach(LocalRenewalStatus.allCases, id: \.rawValue) { Text($0.title).tag($0.rawValue) }
                }.disabled(model.busy)
                if !model.plansReadable { Text("续期记录不可读；禁止提交新操作。").foregroundStyle(.orange) }
                Picker("账户", selection: $accountFilter) {
                    Text("全部账户").tag("")
                    ForEach(Array(Set(model.plans.map(\.accountAlias))).sorted(), id: \.self) { Text($0).tag($0) }
                }.disabled(model.busy)
                Toggle("仅显示需要处理的计划", isOn: $dueOnly).disabled(model.busy)
                if model.plansReadable { Text("显示 \(visiblePlans.count) / \(model.plans.count) 个计划").font(.caption).foregroundStyle(.secondary) }
            }
            Section("批量续期") {
                HStack {
                    Button(signerTitle: "全选当前已绑定") { selectedPlans = Set(visiblePlans.filter{$0.personal != nil}.map(\.id)) }.buttonStyle(.borderless)
                    Spacer()
                    Button(signerTitle: "清除选择") { selectedPlans.removeAll() }.buttonStyle(.borderless)
                }.disabled(model.busy)
                Button {
                    guard viewActive, phase == .active, selectedPlans.isSubset(of: eligibleIDs) else { model.message = "选择已变化，请重新选择。"; return }
                    approvedPlans = visiblePlans.filter { selectedPlans.contains($0.id) && $0.personal != nil }
                    confirmBatch = approvedPlans.count == selectedPlans.count && !approvedPlans.isEmpty
                } label: {
                    SignerActionLabel(title: "处理所选应用（\(selectedPlans.count)）", systemImage: "arrow.triangle.2.circlepath").frame(maxWidth:.infinity)
                }.buttonStyle(.borderedProminent).disabled(model.busy || !model.plansReadable || selectedPlans.isEmpty || !model.connected)
                Text("待核对任务仅回读，其他任务逐项执行。已确认期限与历史不会重置。") .font(.caption).foregroundStyle(.secondary)
                if model.busy { ProgressView(model.message ?? "处理中…") }
                if model.batchRunning && model.batchTotal > 0 {
                    ProgressView(value: Double(model.batchResults.count), total: Double(max(model.batchTotal, 1)))
                    Text("已处理 \(model.batchResults.count) / \(model.batchTotal) 项 · 已确认安装 \(model.batchResults.values.filter { $0 == "已确认安装" }.count) 项")
                        .font(.caption).foregroundStyle(.secondary)
                    if let active = model.plans.first(where: { $0.id == model.batchActivePlanID }) {
                        Label("当前：" + active.sourceName, systemImage: "arrow.triangle.2.circlepath").font(.caption)
                    }
                    Button(signerTitle: model.batchStopRequested ? "已请求停止" : "停止后续续期") { model.stopBatch() }.disabled(model.batchStopRequested)
                    Text("当前操作正常结束，未开始的计划不会提交。") .font(.caption).foregroundStyle(.secondary)
                }
            }
            if model.batchTotal > 0 || !model.batchHistory.isEmpty || model.batchHistoryMessage != nil {
                Section("续期批次历史") {
                    if let warning = model.batchHistoryMessage { Text(warning).font(.caption).foregroundStyle(.orange) }
                    Picker("批次记录", selection: Binding(get: { model.batchSnapshotID }, set: { model.showBatch($0) })) {
                        Text("未选择记录").tag(Optional<UUID>.none)
                        if let id = model.batchSnapshotID, !model.batchHistory.contains(where: { $0.id == id }) {
                            Text("本次未持久化").tag(Optional(id))
                        }
                        ForEach(model.batchHistory) { batch in
                            Text(batch.startedAt.formatted(date: .abbreviated, time: .standard) + " · " + String(batch.approved.count) + " 项 · " + String(batch.id.uuidString.prefix(8))).tag(Optional(batch.id))
                        }
                    }.disabled(model.batchRunning)
                    Button {
                        batchExport = nil; batchExportMessage = nil
                        do { batchExport = try model.selectedBatchReport() }
                        catch { batchExportMessage = "历史记录无法核对或已变化，未生成报告。" }
                    } label: { SignerActionLabel(title: "生成所选批次脱敏报告", systemImage: "doc.text") }
                        .disabled(model.batchRunning || model.batchSnapshotID == nil)
                    if let batchExport {
                        DisclosureGroup("脱敏报告预览") {
                            Text(batchExport).font(.caption.monospaced()).textSelection(.enabled)
                        }
                        ShareLink(item: batchExport) { Label("共享脱敏报告文本", systemImage: "square.and.arrow.up") }
                        Text("仅含所选完整批次的时间、匿名序号、结果分类及是否有操作记录；不包含名称、账户、设备、路径、摘要或 ID。") .font(.caption2).foregroundStyle(.secondary)
                    }
                    if let batchExportMessage { Text(batchExportMessage).font(.caption).foregroundStyle(.orange) }
                    if let date = model.batchStartedAt {
                        Text(date.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                        if !model.batchRunning {
                            Text(model.batchFinishedAt == nil ? "未记录批次结束；缺少结果的项目仍需人工核对。" : "历史批次已结束；不代表全部安装成功或当前设备状态。") .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Picker("结果分类", selection: $batchFilter) {
                        ForEach(LocalRenewalBatchRow.Category.allCases) { category in
                            Text(category == .all ? category.title : category.title + "（" + String(model.batchRows.filter { $0.category == category }.count) + "）").tag(category)
                        }
                    }
                    TextField("筛选批次名称、账户或状态", text: $batchQuery).textInputAutocapitalization(.never).autocorrectionDisabled()
                    Text("显示 \(shownBatchRows.count) / \(model.batchRows.count) 项 · 本次结果独立于计划筛选") .font(.caption).foregroundStyle(.secondary)
                    if shownBatchRows.isEmpty { Text("没有匹配结果").foregroundStyle(.secondary) }
                    ForEach(shownBatchRows) { row in
                        VStack(alignment: .leading, spacing: 5) {
                            Text(row.plan.sourceName).font(.subheadline.weight(.medium))
                            Text(row.plan.accountAlias + " · " + (row.plan.bundleIDs.first ?? "")).font(.caption).foregroundStyle(.secondary)
                            Label(row.title, systemImage: row.category == .confirmed ? "checkmark.seal.fill" : row.active ? "clock.arrow.circlepath" : "clock")
                                .font(.caption.weight(.medium)).foregroundStyle(row.category == .confirmed ? Color.green : Color.secondary)
                            if model.plansReadable, let current = row.currentPlan(in: model.plans) {
                                if let attempt = row.recordedAttempt(in: model.plans) {
                                    Button(signerTitle: "定位本次续期操作") { focusBatch(row, plan: current) }.buttonStyle(.borderless).disabled(model.busy)
                                    Text("操作 ID：" + attempt.id.uuidString).font(.caption2.monospaced()).textSelection(.enabled)
                                    if let receipt = linkedInstall(attempt, plan: current) {
                                        NavigationLink { LocalInstallView(vault: vault, initialReceiptID: receipt.id) } label: { SignerActionLabel(title: "查看本次设备安装回执", systemImage: "iphone.and.arrow.forward") }
                                    }
                                } else {
                                    Button(signerTitle: "定位当前计划（不推定操作）") { focusBatch(row, plan: current) }.buttonStyle(.borderless).disabled(model.busy)
                                    Text(row.operationID == nil ? "此项未记录操作 ID；不关联后续续期。" : "原操作已缺失或存在冲突；仅定位计划。") .font(.caption2).foregroundStyle(.secondary)
                                }
                            } else { Text("当前计划不可定位，保留本次结果。") .font(.caption2).foregroundStyle(.secondary) }
                        }.padding(.vertical, 4)
                    }
                    Text("批次历史仅用于查看，不恢复执行队列。实际续期尝试与设备回执仍保存在原历史中；未取得结果不代表未提交。") .font(.caption).foregroundStyle(.secondary)
                    Button(signerTitle: "清除本次结果面板") { model.clearBatchResults(); batchFilter = .all; batchQuery = "" }.disabled(model.batchRunning)
                }
            }
            ForEach(visiblePlans) { plan in
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Button {
                            if selectedPlans.contains(plan.id) { selectedPlans.remove(plan.id) } else { selectedPlans.insert(plan.id) }
                        } label: {
                            HStack { SignerGlyph(icon: selectedPlans.contains(plan.id) ? "ActionCheck" : "ActionUnselected").foregroundStyle(Color.accentColor); Text(plan.sourceName).font(.headline).foregroundStyle(.primary); Spacer() }
                        }.buttonStyle(.plain).disabled(model.busy || plan.personal == nil)
                        if model.batchActivePlanID == plan.id { ProgressView("正在处理此计划…").font(.caption) }
                        if model.batchRunning, let result = model.batchResults[plan.id] { Text(result).font(.caption.weight(.medium)).foregroundStyle(result == "已确认安装" ? Color.green : Color.orange) }
                        Text(plan.bundleIDs.first ?? "").font(.caption).foregroundStyle(.secondary)
                        Text("账户：" + plan.accountAlias).font(.caption)
                        Label(status(plan).title, systemImage: "calendar.badge.clock").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                        if let expiry = plan.installedExpiry {
                            Text("已确认到期：" + expiry.formatted(date: .abbreviated, time: .shortened)).font(.subheadline)
                        } else {
                            Text("尚未确认首次安装有效期").font(.caption).foregroundStyle(.orange)
                            if plan.canRebindInitialArtifact {
                                NavigationLink { LocalInitialArtifactRecoveryView(vault: vault, plan: plan) } label: { SignerActionLabel(title: "重新绑定已有签名产物", icon: "ActionRefresh") }.disabled(model.busy)
                                NavigationLink { LocalDeviceAppsView(vault: vault) } label: { SignerActionLabel(title: "核对设备并采用已安装回执", systemImage: "iphone.gen3") }.disabled(model.busy)
                            }
                            Text("首次安装不重新申请 Apple 授权；可重新绑定同一原件的已有签名产物，或采用实际设备回执。") .font(.caption).foregroundStyle(.secondary)
                        }
                        if let next = plan.nextDue { LabeledContent("下次计划", value: next.formatted(date: .abbreviated, time: .shortened)).font(.caption) }
                        if plan.retryAfter == .distantFuture { Text("认证暂停：恢复对应 Apple 账户后显式解除暂停。").font(.caption).foregroundStyle(.orange) }
                        if plan.retryAfter == .distantFuture, plan.pendingOperation == nil, plan.personal != nil, plan.attempts.last?.state == .authenticationRequired {
                            NavigationLink { PersonalTeamAccountView(vault: vault, renewalPlan: plan) } label: { SignerActionLabel(title: "恢复此计划的 Apple 账户认证", systemImage: "person.badge.key.fill") }.disabled(model.busy || !model.plansReadable)
                        }
                        if plan.pendingOperation != nil { Text("上次操作待核对，禁止重复提交").font(.caption).foregroundStyle(.orange) }
                        if plan.requiresSourceUpdate {
                            Text("安装已变化；请在已安装应用中采用新的安装回执。自动续期已暂停。").font(.caption).foregroundStyle(.orange)
                            NavigationLink { LocalDeviceAppsView(vault: vault) } label: { SignerActionLabel(title: "核对已安装应用与新回执", systemImage: "iphone.gen3") }
                        } else if plan.pendingOperation == nil, plan.installedExpiry != nil, plan.attempts.last?.state == .needsReview {
                            Text("若设备已完成安装，可核对并采用原操作的回执，无需再次安装。").font(.caption).foregroundStyle(.secondary)
                            NavigationLink { LocalDeviceAppsView(vault: vault) } label: { SignerActionLabel(title: "核对设备并采用已安装回执", systemImage: "iphone.gen3") }.disabled(model.busy)
                        }
                        DisclosureGroup("当前续期源") {
                            sourceHistory(name: plan.sourceName, digest: plan.sourceSHA256, binding: plan.personal, bundleIDs: plan.bundleIDs)
                            if vault.files.contains(where: { $0.name == plan.sourceName && ["user-original", "unclassified", "server-original"].contains(vault.classification($0)) }) {
                                Text("本机存在同名原件；续期时仍核对原始 SHA-256。") .font(.caption2).foregroundStyle(.secondary)
                            } else { Text("当前原始 IPA 缺失或归类已变化。") .font(.caption).foregroundStyle(.orange) }
                        }
                        if let revisions = plan.sourceRevisions, !revisions.isEmpty {
                            DisclosureGroup("历史续期源 · \(revisions.count)") {
                                ForEach(Array(revisions.enumerated()),id:\.offset) { item in
                                    VStack(alignment:.leading,spacing:4) {
                                        sourceHistory(name: item.element.sourceName, digest: item.element.sourceSHA256, binding: item.element.binding, bundleIDs: plan.bundleIDs)
                                        Text("替换时间：" + item.element.replacedAt.formatted(date:.abbreviated,time:.shortened)).font(.caption).foregroundStyle(.secondary)
                                        if let expiry = item.element.installedExpiry { Text("历史确认到期：" + expiry.formatted(date:.abbreviated,time:.shortened)).font(.caption2).foregroundStyle(.secondary) }
                                    }
                                }
                            }
                        }
                    }.padding(.vertical, 4)
                    Toggle("自动续期", isOn: Binding(get: { plan.automatic }, set: { model.configure(plan, automatic: $0, leadHours: plan.leadHours) })).disabled(model.busy)
                    Picker("提前时间", selection: Binding(get: { plan.leadHours }, set: { model.configure(plan, automatic: plan.automatic, leadHours: $0) })) {
                        Text("24 小时").tag(24); Text("48 小时").tag(48); Text("72 小时").tag(72)
                    }.disabled(model.busy)
                    if plan.personal == nil { Text("旧计划尚未绑定个人签名记录").font(.caption).foregroundStyle(.secondary) }
                    Button(signerTitle: plan.pendingOperation == nil ? (plan.installedExpiry == nil ? "首次安装" : "立即续期") : "核对上次续期") { singlePlan = plan; confirmSingle = true }.disabled(model.busy || !model.connected || plan.personal == nil)
                    if plan.pendingOperation != nil { Button(signerTitle: "已人工核对，暂停并保留记录") { reviewPlan = plan; showReview = true }.disabled(model.busy) }
                    Button(signerTitle: plan.remindersEnabled == true ? "关闭到期提醒" : "开启到期提醒") { Task { await model.reminder(for: plan) } }.disabled(plan.installedExpiry == nil || model.busy)
                    if !plan.attempts.isEmpty {
                        DisclosureGroup("续期历史 · \(plan.attempts.count)") {
                            ForEach(plan.attempts.reversed()) { attempt in
                                attemptRow(attempt, plan: plan)
                            }
                        }
                    }
                }
            }
            Section { Text("真正的续期必须取得新的 Apple 描述文件、重新签名、安装并查询设备确认。自动后台运行由 iOS 调度，不能保证精确时刻。VPN 只用于本机安装连接，不影响手工证书签名。") .font(.footnote).foregroundStyle(.secondary) }
            if let message = model.message { Section { Text(message).font(.caption).foregroundStyle(.secondary) } }
        }.navigationTitle("应用续期").searchable(text: $query, prompt: "名称、账户、Bundle ID 或记录 ID").onAppear { viewActive = true; vault.refresh(); model.reload(); installer.reload(); reloadRenewalHistory() }
            .refreshable { vault.refresh(); model.reload(); installer.reload(); reloadRenewalHistory() }
            .onChange(of: model.plansReadable) { readable in if !readable { selectedPlans.removeAll(); invalidateApprovals() } }
            .onChange(of: accountFilter) { _ in selectedPlans.removeAll() }
            .onChange(of: dueOnly) { _ in selectedPlans.removeAll() }
            .onChange(of: statusFilter) { _ in selectedPlans.removeAll() }
            .onChange(of: query) { _ in selectedPlans.removeAll() }
            .onChange(of: focusedPlanID) { _ in selectedPlans.removeAll() }
            .onChange(of: model.plans) { _ in selectedPlans.formIntersection(eligibleIDs); reloadRenewalHistory() }
            .onChange(of: installer.records) { _ in reloadRenewalHistory() }
            .onChange(of: model.batchSnapshotID) { _ in batchFilter = .all; batchQuery = ""; batchExport = nil; batchExportMessage = nil }
            .onChange(of: model.batchRunning) { running in
                if running { batchExport = nil; batchExportMessage = nil }
                if !running { selectedPlans.subtract(model.batchResults.filter { $0.value == "已确认安装" }.map(\.key)) }
            }
            .onDisappear { viewActive = false; invalidateApprovals(); model.stopBatch(); batchExport = nil; batchExportMessage = nil }
            .onChange(of: phase) { value in
                if value != .active {
                    invalidateApprovals(); model.stopBatch()
                    selectedPlans.removeAll()
                    batchExport = nil; batchExportMessage = nil
                } else if viewActive {
                    model.reload(); installer.reload(); reloadRenewalHistory()
                }
            }
            .confirmationDialog("确认处理此续期计划？",isPresented:$confirmSingle,titleVisibility:.visible) {
                Button("确认") {
                    guard viewActive, phase == .active, let plan = singlePlan else { return }
                    singlePlan = nil
                    let approval = approvalGeneration
                    Task {
                        guard viewActive, phase == .active, approval == approvalGeneration else { return }
                        model.reload()
                        guard model.plansReadable, model.plans.contains(plan),
                              plan.pendingOperation == plan.pendingAttemptID(in: model.plans) else {
                            model.message = "计划已变化或续期记录冲突，请重新核对。"; return
                        }
                        await model.refresh(plan)
                    }
                }
                Button("取消",role:.cancel) { singlePlan = nil }
            } message: {
                if let plan = singlePlan {
                    Text(plan.sourceName + (plan.pendingOperation != nil ? "；仅核对上次操作，不重复提交。" :
                        plan.requiresInitialArtifact ? "；仅安装指定签名产物，不申请新授权。" : "；将重新申请授权、签名并安装。"))
                }
            }
            .confirmationDialog("处理所选应用？",isPresented:$confirmBatch,titleVisibility:.visible) {
                Button("确认批量续期") {
                    let approval = approvedPlans; approvedPlans = []
                    let generation = approvalGeneration
                    Task {
                        guard generation == approvalGeneration else { return }
                        model.reload()
                        let ids = Set(approval.map(\.id))
                        guard viewActive, phase == .active, model.plansReadable, !model.busy, !ids.isEmpty, ids == selectedPlans, ids.isSubset(of: eligibleIDs),
                              approval.allSatisfy({ model.plans.contains($0) && $0.pendingOperation == $0.pendingAttemptID(in: model.plans) }) else {
                            model.message = "计划或筛选结果已变化，请重新选择确认。"; return
                        }
                        await model.refreshSelected(approval)
                    }
                }; Button("取消",role:.cancel) { approvedPlans = [] }
            } message: { Text("本次确认 \(approvedPlans.count) 个应用。仅使用已绑定账户、设备与原始 IPA；不卸载、不清空数据。") }
            .confirmationDialog("确认已核对 Apple 账户和设备安装结果？",isPresented:$showReview,titleVisibility:.visible) {
                Button("暂停该次计划并保留记录") {
                    if viewActive, phase == .active, let reviewPlan { model.acknowledge(reviewPlan) }
                    reviewPlan = nil
                }
                Button("取消",role:.cancel) { }
            } message: { Text("不重复安装、不更新已确认有效期；需要时再手动开始新一次续期。") }
    }
    @State private var approvalGeneration = UUID()
    private func invalidateApprovals() {
        approvalGeneration = UUID()
        approvedPlans = []; singlePlan = nil; reviewPlan = nil
        confirmBatch = false; confirmSingle = false; showReview = false
    }
}

struct AnisetteSettingsView: View {
    @AppStorage("ipaSigner.local.anisette.custom.v1") private var customJSON = "[]"
    @AppStorage("ipaSigner.local.anisette.selected.v1") private var selected = ""
    @State private var name = ""
    @State private var address = ""
    @State private var message: String?
    private var custom: [AnisetteEndpoint]? { try? JSONDecoder().decode([AnisetteEndpoint].self, from: Data(customJSON.utf8)) }
    var body: some View {
        List {
            Section {
                Label("Anisette V3", systemImage: "network.badge.shield.half.filled").font(.title2.bold())
                Text("账户登录使用独立的 V3 连接，不向 Anisette 发送 Apple ID、密码、验证码或配对资料。服务器可用性仍需实际验证。") .font(.caption).foregroundStyle(.secondary)
            }
            Section("可用服务器配置") {
                ForEach(AnisetteEndpoint.presets + (custom ?? [])) { endpoint in
                    Button {
                        selected = endpoint.id
                    } label: {
                        HStack {
                            SignerGlyph(icon: "ActionLink").accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 4) { Text(endpoint.name).font(.headline); Text(endpoint.id).font(.caption).foregroundStyle(.secondary) }
                            Spacer(); if selected == endpoint.id { Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.accentColor) }
                        }.padding(.vertical, 4)
                    }.buttonStyle(.plain)
                }
            }
            Section("自建 / 自定义服务器") {
                TextField("名称", text: $name)
                TextField("https://anisette.example.com", text: $address).keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                Button(signerTitle: "添加 HTTPS 服务器") {
                    do {
                        let value = try AnisetteEndpoint.custom(name: name, address: address)
                        guard var entries = custom, !(AnisetteEndpoint.presets + entries).contains(where: { $0.id == value.id }) else { throw LocalRenewalError.invalidPlan }
                        entries.append(value); customJSON = String(decoding: try JSONEncoder().encode(entries), as: UTF8.self); selected = value.id; name = ""; address = ""; message = nil
                    } catch { message = error.localizedDescription }
                }
                if let message { Text(message).font(.caption).foregroundStyle(.orange) }
            }
        }.navigationTitle("Anisette 服务器")
    }
}

/// Recovery is a read/choose/save flow, not a second signing or install action.
@MainActor private struct LocalInitialArtifactRecoveryView: View {
    @ObservedObject var vault: DocumentVault
    let plan: LocalRenewalPlan
    @ObservedObject private var model = LocalRenewalWorkspace.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var candidates: [LocalSignRecord] = []
    @State private var readable = false
    @State private var approved: LocalSignRecord?
    @State private var confirm = false
    @State private var active = false
    private var current: Bool { model.plansReadable && model.plans.contains(plan) && plan.canRebindInitialArtifact }
    var body: some View {
        List {
            Section("当前计划") {
                LabeledContent("应用", value: plan.sourceName)
                LabeledContent("账户", value: plan.accountAlias)
                Text("选择同一原始 IPA、组件及个人授权的已有产物。保存绑定不会安装应用，也不会再次向 Apple 申请授权。") .font(.caption).foregroundStyle(.secondary)
                if !current { Text("计划已变化，请返回重新选择。") .foregroundStyle(.orange) }
            }
            Section("可重新绑定的签名记录 · \(candidates.count)") {
                if !readable { Text("签名历史或待入库记录不可读取。") .foregroundStyle(.orange) }
                else if candidates.isEmpty { Text("没有可用的已入库个人签名产物。请在个人签名工作台手工生成新产物，或核对设备现有安装。") .font(.footnote).foregroundStyle(.secondary) }
                ForEach(candidates) { item in
                    VStack(alignment: .leading, spacing: 6) {
                        Label(item.outputName, systemImage: "signature").font(.subheadline.weight(.medium))
                        Text(item.created.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                        if let expiry = item.profileExpiry { LabeledContent("记录的授权到期", value: expiry.formatted(date: .abbreviated, time: .shortened)).font(.caption) }
                        if plan.personal?.initialArtifactID == item.id { Label("当前绑定", systemImage: "checkmark.circle").font(.caption).foregroundStyle(.secondary) }
                        Button(signerTitle: "绑定此产物") { approved = item; confirm = true }.disabled(!current || model.busy)
                    }
                }
            }
            if model.busy { ProgressView("正在核对原始 IPA 与签名产物…") }
            if let message = model.message { Text(message).font(.footnote).foregroundStyle(.secondary) }
        }.navigationTitle("恢复首次安装")
            .onAppear { active = true; reload() }
            .refreshable { reload() }
            .onDisappear { active = false; approved = nil; confirm = false }
            .onChange(of: phase) { value in if value != .active { approved = nil; confirm = false } }
            .confirmationDialog("重新绑定该签名产物？", isPresented: $confirm, titleVisibility: .visible) {
                Button("确认绑定，不安装") {
                    guard let selection = approved, active, phase == .active, current else { return }
                    approved = nil
                    Task { guard active, phase == .active, current else { return }; if await model.rebindInitial(plan, publication: selection, vault: vault) { dismiss() } }
                }
                Button("取消", role: .cancel) { approved = nil }
            } message: { Text(approved?.outputName ?? "") }
    }
    private func reload() {
        vault.refresh(); model.reload(); candidates = []; readable = false; approved = nil; confirm = false
        do {
            let history = try vault.signHistory().load(), pending = try vault.manualPublications().pending()
            candidates = LocalSignRecord.initialReplacementCandidates(sourceName: plan.sourceName, sourceDigest: plan.sourceSHA256,
                bundleIDs: plan.bundleIDs, history: history, pending: pending).filter { item in
                    guard let record = try? PersonalProvisionRecord.load(item.id), let binding = plan.personal,
                          record.accountAlias == plan.accountAlias, record.team == binding.teamID, record.deviceID == binding.deviceID,
                          record.remap == binding.remap, record.targetIDs == plan.bundleIDs, record.sourceName == plan.sourceName,
                          record.sourceSHA256 == plan.sourceSHA256, record.earliestExpiry > Date(),
                          record.installReference?.digest == item.outputSHA256,
                          let file = vault.files.first(where: { $0.name == item.outputName }) else { return false }
                    return vault.classification(file) == "local-experimental-signed"
                }
            readable = true
        } catch { candidates = [] }
    }
}
