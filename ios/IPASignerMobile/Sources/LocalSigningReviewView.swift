import SwiftUI
import UniformTypeIdentifiers
import Darwin

/// Local identity and profile workspace. Optional encrypted P12 library; no password or extracted key storage.
/// Experimental outputs use a private copy; Apple CMS trust is not verified.
@MainActor struct LocalSigningReviewView: View {
    let ids: [String]
    var sourceIPA: URL? = nil
    @ObservedObject var vault: DocumentVault
    @State private var reviewedSource: LocalFileDeletionApproval?
    @State private var draftURL: URL?
    @State private var draftSummary: String?
    @State private var candidateURL: URL?
    @State private var candidateInstallDigest: String?
    @State private var candidateSummary: String?
    @State private var profiles: [LocalProfileMetadata] = []
    @State private var reusableSets: [LocalProfileLibrary.Summary] = []
    @State private var reuseMessage: String?
    private var exactReuseOnly: Bool {
        targetIDs != ids || targetIDs.contains("com.deerma.ipasigner.mobile") || targetIDs.contains(NativeLocalPreset.gestaltTarget)
    }
    @State private var showingImporter = false
    @State private var message: String?
    @State private var selectingIdentity = false
    @State private var p12URL: URL?
    @State private var passphrase = ""
    @State private var identity: LocalSigningIdentity?
    @State private var rememberContainer = false
    @State private var library: [URL] = []
    @State private var removeCandidate: URL?
    @State private var confirmRemove = false
    @State private var pendingProfileChange: LocalProfileLibrary.ChangeApproval?
    @State private var confirmProfileChange = false
    @State private var signingWorker: Task<ManualSigningResult, Error>?
    @State private var cancelling = false
    private var signing: Bool { signingWorker != nil }
    @Environment(\.scenePhase) private var scenePhase
    private var targetIDs: [String] { NativeLocalPreset.targetIDs(ids) }
    private var serverRequired: Bool { NativeLocalPreset.requiresServer(ids) }
    private var plan: LocalProfilePlan {
        .evaluate(ids: targetIDs, profiles: profiles, requireExactSelection: true)
    }

    var body: some View {
        List {
            Section("本机组件授权准备") {
                ForEach(targetIDs, id: \.self) { Text($0).font(.caption.monospaced()) }
                if serverRequired { Text("此应用请使用服务器专用签名模式。") .foregroundStyle(.orange) }
                else if targetIDs != ids { Text("GestaltX 仅支持官方 v1.1.1 原包的受限 ID 映射，生成前核对 SHA-256。") .font(.caption) }
                Button(signerTitle: "读取已保存组件配置") { do { let saved = try LocalProfileLibrary.load(ids:targetIDs); guard !saved.isEmpty else { reuseMessage = "没有完整匹配的配置，请查看候选。"; return }; clearIdentity(); profiles = saved; message = "已读取本机配置" } catch { message = error.localizedDescription } }
                if !serverRequired {
                    Button(signerTitle: "匹配本机已保存配置") { refreshReusableSets() }
                    if let reuseMessage { Text(reuseMessage).font(.caption).foregroundStyle(.secondary) }
                    ForEach(reusableSets) { candidate in
                        Button {
                            do {
                                let selected = try LocalProfileLibrary.reusableProfiles(ids: targetIDs, savedIDs: candidate.ids, exactOnly: exactReuseOnly)
                                guard LocalProfileLibrary.profileDigests(selected) == candidate.profileSHA256 else { throw LocalProfileMetadata.Failure.invalid }
                                clearIdentity(); profiles = selected; message = "已采用匹配组件；请重新验证 P12。"
                            } catch { message = "配置已失效或发生变化，请重新匹配。"; refreshReusableSets() }
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Label(candidate.title, systemImage: candidate.presentation.favorite ? "star.fill" : "checkmark.seal")
                                Text(Set(candidate.ids) == Set(targetIDs) ? "完整匹配" : "精确组件子集").font(.caption)
                                Text(candidate.team + " · " + (candidate.development ? "开发" : "分发")).font(.caption)
                                Text("最早到期：" + candidate.expiry.formatted(date: .abbreviated, time: .omitted)).font(.caption)
                                Text(candidate.ids.joined(separator: " · ")).font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    }
                    Text("候选仅来自单套保存配置；不会拼接不同 Team、通配符或自动采用。仍须验证共同 P12 和实际权限。").font(.caption).foregroundStyle(.secondary)
                }
                Button(signerTitle: "保存本次组件配置") { prepareProfileChange(removing: false) }
                    .disabled(!plan.completeMetadata || serverRequired)
                Button(signerTitle: "移除已保存组件配置", role:.destructive) { prepareProfileChange(removing: true) }
                Button(signerTitle: "选择主程序与扩展描述文件") { selectingIdentity = false; showingImporter = true }
                if !profiles.isEmpty {
                    ForEach(Array(profiles.enumerated()), id: \.offset) { entry in
                        VStack(alignment: .leading) {
                            Text(entry.element.appID).font(.caption.monospaced())
                            Text("到期：" + entry.element.expires.formatted(date: .abbreviated, time: .omitted)).font(.caption2)
                            Button(signerTitle: "移除此 Profile", role: .destructive) { clearIdentity(); profiles.remove(at: entry.offset) }
                        }
                    }
                    Button(signerTitle: "清空本次选择") { profiles = []; message = nil; clearIdentity() }
                }
                Text("只解析本次所选 Profile 的 CMS 内容，不验证其签名或信任链，P12 可选保存原加密容器，不保存密码或提取后的私钥，不上传。")
                    .font(.caption).foregroundStyle(.secondary)
                if let message { Text(message).font(.caption).foregroundStyle(.orange) }
            }.disabled(signing)
            Section("本机签名身份") {
                Button(signerTitle: "选择 P12 / PFX") { selectingIdentity = true; showingImporter = true }
                    .disabled(!plan.completeMetadata || serverRequired)
                ForEach(library, id: \.self) { url in
                    HStack {
                        Button(signerTitle: "使用本地证书 " + String(url.lastPathComponent.prefix(12))) {
                            clearIdentity(); rememberContainer = false; p12URL = url
                        }.disabled(!plan.completeMetadata || serverRequired)
                        Spacer()
                        Button(role: .destructive) { removeCandidate = url; confirmRemove = true } label: { SignerGlyph(icon: SignerActionIcon.forSymbol("trash")).accessibilityLabel("删除") }.buttonStyle(.borderless)
                    }
                }
                if p12URL != nil {
                    Toggle("保留加密 P12 文件到本机证书库", isOn: $rememberContainer)
                    SecureField("P12 密码", text: $passphrase)
                    Button(signerTitle: "导入并验证私钥签名") { importIdentity() }
                }
                if let identity {
                    LabeledContent("共同证书", value: String(identity.certificateSHA256.prefix(12)))
                    Text("本机私钥签名和证书公钥验证成功；尚未生成 IPA 代码签名。").font(.caption)
                    Button(signerTitle: "清除本次签名身份") { clearIdentity() }
                }
            }.disabled(signing)
            if sourceIPA != nil, identity != nil || signing || candidateURL != nil {
                Section("本机签名与导出") {
                    if signing {
                        ProgressView(cancelling ? "正在取消签名…" : "正在校验、签名与重打包…")
                        Button(signerTitle: "取消本次签名",role:.destructive) { cancelling = true; signingWorker?.cancel() }.disabled(cancelling)
                        Text("取消在安全处理边界生效；已发布的完整产物保留。") .font(.caption).foregroundStyle(.secondary)
                    }
                    Button(signerTitle: "生成完整实验 IPA（未验证）") { buildArchive() }
                        .disabled(signing || identity == nil || !plan.completeMetadata || serverRequired)
                    if let candidateSummary { Text(candidateSummary).font(.caption) }
                    if let candidateURL {
                        if let digest = candidateInstallDigest {
                            NavigationLink { LocalInstallView(vault: vault, initialArtifacts: [candidateURL.lastPathComponent: digest]) } label: { SignerActionLabel(title: "本机安装", systemImage: "iphone.and.arrow.forward") }
                        } else {
                            Text("安装入口暂不可用，请先在签名历史核对并恢复入库。") .font(.caption).foregroundStyle(.orange)
                        }
                        ShareLink(item: candidateURL) { Label("导出签名 IPA", systemImage: "square.and.arrow.up") }
                        Text("产物已保存在本机文件库，切换模式不会删除。").font(.caption).foregroundStyle(.secondary)
                    }
                    Button(signerTitle: "生成主程序签名结构草稿") { buildDraft() }
                        .disabled(signing || identity == nil || !plan.completeMetadata || serverRequired || targetIDs != ids)
                    if let draftSummary { Text(draftSummary).font(.caption) }
                    if let draftURL { ShareLink(item: draftURL) { Label("导出诊断 ZIP（不可安装）", systemImage: "square.and.arrow.up") } }
                    Text("完整实验 IPA 按子组件、主程序顺序签名，使用原始 Profile。磁盘暂存支持最多 8 GiB 展开数据，支持受控 thin/FAT ARM64 磁盘签名至单文件 1 GiB；Apple 信任链和系统安装均未验证，不会自动发布安装链接。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("授权准备结果") {
                LabeledContent("精确匹配", value: "\(plan.matchedCount)/\(plan.componentCount)")
                LabeledContent("共同证书数", value: String(plan.commonCertificateCount))
                if let expiry = plan.earliestExpiry { LabeledContent("最早到期", value: expiry.formatted(date: .abbreviated, time: .omitted)) }
                if plan.completeMetadata { Text("元数据条件齐全；仍须验证 Apple CMS 信任链、实际签名与设备授权。") }
                ForEach(Array(plan.findings.enumerated()), id: \.offset) { item in Text(item.element).font(.caption).foregroundStyle(.orange) }
                Text("已提供主程序、普通分享扩展、Framework 和 dylib 的实验归档签名；Apple 信任、资源封印兼容性及安装仍未验证。本机安装候选已接入外部 LocalDevVPN，尚未真机验证；也可继续导出。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("本地签名准备")
        .fileImporter(isPresented: $showingImporter, allowedContentTypes: [.item], allowsMultipleSelection: !selectingIdentity) { result in
            do {
                let urls = try result.get()
                if selectingIdentity {
                    guard urls.count == 1 else { throw LocalSigningIdentity.Failure.invalidFile }
                    clearIdentity(); p12URL = urls[0]; return
                }
                guard !urls.isEmpty, urls.count <= 32 else { throw LocalProfileMetadata.Failure.invalid }
                let loaded = try urls.map(LocalProfileMetadata.read)
                clearIdentity()
                var merged = profiles
                for entry in loaded where !merged.contains(where: { $0.rawCMS == entry.rawCMS }) { merged.append(entry) }
                guard merged.count <= 32 else { throw LocalProfileMetadata.Failure.invalid }
                profiles = merged
                message = nil
            } catch { message = error.localizedDescription }
        }
        .task {
            if let sourceIPA, reviewedSource == nil {
                let scoped = sourceIPA.startAccessingSecurityScopedResource()
                defer { if scoped { sourceIPA.stopAccessingSecurityScopedResource() } }
                reviewedSource = LocalFileDeletionApproval.capture(sourceIPA)
                if reviewedSource == nil { message = "无法核对原始 IPA，请返回文件库重新选择。" }
            }
            refreshLibrary()
            if profiles.isEmpty, !serverRequired, let saved = try? LocalProfileLibrary.load(ids: targetIDs) { profiles = saved }
        }
        .confirmationDialog("删除所选本机加密 P12？", isPresented: $confirmRemove) {
            Button("删除本机文件", role: .destructive) {
                if let url = removeCandidate { do { clearIdentity(); try LocalP12Library.remove(url); refreshLibrary() } catch { message = error.localizedDescription } }
                removeCandidate = nil
            }
        }
        .confirmationDialog("更改已保存的组件配置？", isPresented: $confirmProfileChange, titleVisibility: .visible) {
            if let change = pendingProfileChange {
                Button(change.proposed.isEmpty ? "移除配置" : "替换已有配置", role: .destructive) { applyProfileChange(change) }
            }
            Button("取消", role: .cancel) { pendingProfileChange = nil }
        } message: {
            Text("原配置将不再保留，请先备份原描述文件。不会删除 P12、IPA 或历史记录。")
        }
        .onDisappear { clearIdentity() }
        .onChange(of: scenePhase) { phase in if phase == .background { clearIdentity() } }
    }

    private func prepareProfileChange(removing: Bool) {
        guard scenePhase == .active, !signing, removing || (!serverRequired && plan.completeMetadata) else { return }
        do {
            let change = try LocalProfileLibrary.ChangeApproval(ids: targetIDs, proposed: removing ? [] : profiles)
            if change.stored == change.proposed {
                message = removing ? "没有可移除的保存配置。" : "本机已保存相同配置。"
            } else if change.stored.isEmpty {
                applyProfileChange(change)
            } else {
                pendingProfileChange = change
                confirmProfileChange = true
            }
        } catch { message = "已有配置无法读取，未修改。" }
    }
    private func applyProfileChange(_ change: LocalProfileLibrary.ChangeApproval) {
        defer { pendingProfileChange = nil }
        let removing = change.proposed.isEmpty
        guard scenePhase == .active, !signing, removing || (!serverRequired && plan.completeMetadata),
              change.stored.isEmpty || pendingProfileChange == change,
              (try? LocalProfileLibrary.ChangeApproval(ids: targetIDs, proposed: removing ? [] : profiles)) == change else {
            message = "配置或选择已变化，未修改，请重新核对。"
            return
        }
        do {
            if removing {
                try LocalProfileLibrary.remove(ids: targetIDs)
                message = "已移除保存的配置，当前选择保持不变。"
            } else {
                try LocalProfileLibrary.save(ids: targetIDs, profiles: profiles)
                message = "本机配置已保存。"
            }
            refreshReusableSets()
        } catch { message = error.localizedDescription }
    }
    private func clearDraft() {
        if let draftURL { try? FileManager.default.removeItem(at: draftURL) }
        draftURL = nil; draftSummary = nil
    }
    private func clearCandidate() {
        // Completed artifacts are durable library files, never removed on leaving this screen.
        candidateURL=nil;candidateSummary=nil;candidateInstallDigest=nil
    }
    private func clearIdentity() {
        // Navigation/background cancels the cooperative worker, but never
        // deletes an already published IPA or its signing history.
        if let signingWorker { signingWorker.cancel(); cancelling = true }
        pendingProfileChange = nil; confirmProfileChange = false
        clearDraft(); clearCandidate(); identity = nil; passphrase = ""; p12URL = nil; rememberContainer = false
    }
    private func refreshReusableSets() {
        reusableSets = []; reuseMessage = nil
        guard !serverRequired else { return }
        do {
            reusableSets = try LocalProfileLibrary.reusableSets(ids: targetIDs, exactOnly: exactReuseOnly)
            reuseMessage = reusableSets.isEmpty ? "未找到当前有效配置。" : "找到 \(reusableSets.count) 套候选，请确认采用。"
        } catch { reuseMessage = "已保存配置无法读取，原配置保留。" }
    }
    private func refreshLibrary() { do { library = try LocalP12Library.entries() } catch { message = error.localizedDescription } }
    private func currentSource(_ url: URL) -> LocalFileDeletionApproval? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let reviewedSource, reviewedSource.url == url, reviewedSource.unchanged else {
            clearIdentity()
            message = "原始 IPA 已变化或不可读取，请返回文件库重新选择。"
            return nil
        }
        return reviewedSource
    }
    private func buildArchive() {
        let approvedPlan = plan
        guard scenePhase == .active, !signing, !serverRequired, let identity, let sourceIPA,
              approvedPlan.authorizes(certificateSHA256: identity.certificateSHA256),
              let approved = currentSource(sourceIPA) else { return }
        clearDraft(); clearCandidate(); message = nil; cancelling = false
        let id = UUID(), sourceIDs = ids, targets = targetIDs, expiry = approvedPlan.earliestExpiry
        let rawProfiles = profiles.map(\.rawCMS)
        let publications: ManualPublicationStore
        do { publications = try vault.manualPublications() }
        catch { message = "签名历史目录无法打开，未开始签名。"; return }
        let url = vault.directory.appendingPathComponent(id.uuidString + ".experimental.ipa")
        // The worker owns this identity exclusively. No password or private key
        // is saved to disk. A subsequent signature requires explicit reimport.
        self.identity = nil; passphrase = ""; p12URL = nil
        let worker = Task.detached(priority:.userInitiated) {
            try ManualSigningResult.build(source:sourceIPA,approval:approved,sourceIDs:sourceIDs,profiles:rawProfiles,identity:identity,destination:url,id:id,targets:targets,expiry:expiry,publications:publications)
        }
        signingWorker = worker
        Task { @MainActor in
            defer { signingWorker = nil; cancelling = false }
            do {
                let result = try await worker.value
                // Publication is the commit point. Always retain a complete
                // output even if cancellation arrived after the atomic move.
                candidateURL = result.output
                vault.refresh()
                candidateSummary = "已处理 \(result.componentCount) 个组件；产物已保存，未验证 Apple 信任与安装。"
                do {
                    guard let approval = result.approval, approval.unchanged else { throw VaultError.unsafeSource }
                    try vault.finishManualPublication(result.record, file: result.output, approval: approval)
                    candidateInstallDigest = result.record.outputSHA256
                    message = nil
                } catch { message = "IPA 已保存，但入库未完成；可在本机签名历史恢复。原始 IPA 与产物均未删除。" }
                await LocalOperationNotices.post(.signingPrepared)
            } catch is CancellationError { message = "签名已取消，原始 IPA 和历史保留。" }
            catch { message = "实验 IPA 生成失败：" + error.localizedDescription; await LocalOperationNotices.post(.signingUnfinished) }
        }
    }
    private func buildDraft() {
        clearDraft()
        guard scenePhase == .active, !signing, !serverRequired, targetIDs == ids,
              let identity, let sourceIPA, let main = ids.first,
              plan.authorizes(certificateSHA256: identity.certificateSHA256),
              let profile = profiles.first(where: { $0.appID == $0.team + "." + main }),
              let approved = currentSource(sourceIPA) else { return }
        do {
            let draft = try NativeSignatureDraft.build(ipa: sourceIPA, identifier: main, profile: profile, identity: identity)
            guard approved.unchanged else { throw VaultError.unsafeSource }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("signature-draft-" + UUID().uuidString + ".zip")
            try NativeSignatureDraft.export(draft, to: url)
            draftURL = url
            draftSummary = "CDHash: " + draft.cdhash + "；签名结构 " + String(draft.superBlob.count) + " 字节；预留空间 " + String(draft.reservedBytes) + " 字节；最终空间 " + String(draft.finalCapacity) + " 字节；架构数 " + String(draft.sliceCount) + "。不可安装。"
            message = nil
        } catch { message = "草稿生成失败：" + error.localizedDescription }
    }
    private func importIdentity() {
        defer { passphrase = ""; p12URL = nil }
        identity = nil
        guard scenePhase == .active, !signing, !serverRequired, let url = p12URL, plan.completeMetadata else { return }
        if let sourceIPA, currentSource(sourceIPA) == nil { return }
        do {
            if rememberContainer {
                identity = try LocalP12Library.archiveAndLoad(url, password: passphrase, authorizedCertificates: plan.commonCertificateHashes)
                refreshLibrary()
            } else { identity = try LocalSigningIdentity.load(url, password: passphrase, authorizedCertificates: plan.commonCertificateHashes) }
            message = nil
        } catch { message = error.localizedDescription }
    }
}

/// Worker-local preparation and commit; no SwiftUI or keychain access from the
/// worker. Build against the private snapshot, not a mutable shared vault path.
struct ManualSigningResult: Sendable {
    let output: URL
    let componentCount: Int
    let record: LocalSignRecord
    let approval: LocalFileDeletionApproval?
    static func build(source: URL, approval: LocalFileDeletionApproval, sourceIDs: [String], profiles: [Data], identity: LocalSigningIdentity, destination: URL, id: UUID, targets: [String], expiry: Date?, publications: ManualPublicationStore, expectedSourceDigest: String? = nil) throws -> Self {
        let fm = FileManager.default
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        guard approval.url == source, approval.unchanged else { throw VaultError.unsafeSource }
        let attrs = try source.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey])
        guard attrs.isRegularFile == true, attrs.isSymbolicLink == false, let size = attrs.fileSize,
              size > 0, Int64(size) <= 4*1024*1024*1024 else { throw VaultError.unsafeSource }
        try Task.checkCancellation()
        let work = fm.temporaryDirectory.appendingPathComponent("manual-sign-"+UUID().uuidString,isDirectory:true)
        try fm.createDirectory(at:work,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700,.protectionKey:FileProtectionType.completeUntilFirstUserAuthentication])
        defer { try? fm.removeItem(at:work) }
        let frozen = work.appendingPathComponent("source.ipa")
        try fm.copyItem(at:source,to:frozen)
        // The source may be edited while copying; never sign a changed input.
        guard approval.unchanged, let copy = LocalFileDeletionApproval.capture(frozen),
              copy.size == approval.size else { throw VaultError.unsafeSource }
        try Task.checkCancellation()
        let sourceDigest = try PersonalSignRequest.digest(frozen)
        if let expectedSourceDigest, sourceDigest != expectedSourceDigest { throw VaultError.unsafeSource }
        let inspection = try ArchiveWorkbench.inspect(frozen)
        guard let main = inspection.bundleID, main == sourceIDs.first,
              Set([main]+inspection.extensionIDs) == Set(sourceIDs),
              inspection.extensionIDs.count+1 == sourceIDs.count else { throw VaultError.unsafeSource }
        let staging = work.appendingPathComponent(destination.lastPathComponent)
        let decoded = try profiles.map(LocalProfileMetadata.decode)
        let plan = LocalProfilePlan.evaluate(ids: targets, profiles: decoded, requireExactSelection: true)
        guard targets == NativeLocalPreset.targetIDs(sourceIDs), !NativeLocalPreset.requiresServer(sourceIDs),
              plan.earliestExpiry == expiry, plan.authorizes(certificateSHA256: identity.certificateSHA256) else {
            throw LocalSigningIdentity.Failure.notAuthorized
        }
        guard approval.unchanged, copy.unchanged else { throw VaultError.unsafeSource }
        try Task.checkCancellation()
        let receipt = try NativeIPAArchiveSigner.build(ipa:frozen,profiles:decoded,identity:identity,to:staging)
        guard let stagedApproval = LocalFileDeletionApproval.capture(receipt.output) else { throw VaultError.unsafeSource }
        let outputDigest = try PersonalSignRequest.digest(receipt.output)
        guard stagedApproval.unchanged else { throw VaultError.unsafeSource }
        try Task.checkCancellation()
        // Atomic, non-overwriting publication on the app container filesystem.
        // Never fall back to copying a partial file into the visible library.
        let record = LocalSignRecord(id:id,sourceName:source.lastPathComponent,outputName:destination.lastPathComponent,bundleIDs:targets,created:Date(),profileExpiry:expiry,status:"artifact_created_unverified",sourceSHA256:sourceDigest,outputSHA256:outputDigest)
        try publications.stage(record)
        guard link(receipt.output.path,destination.path) == 0 else {
            let failure = errno
            try? publications.remove(record)
            if failure == EEXIST { throw VaultError.duplicate }
            throw VaultError.unsafeSource
        }
        let published = LocalFileDeletionApproval.capture(destination)
        let approval = published.flatMap { value -> LocalFileDeletionApproval? in
            guard value.inode == stagedApproval.inode, value.volume == stagedApproval.volume,
                  value.size == stagedApproval.size, value.modified == stagedApproval.modified,
                  value.created == stagedApproval.created else { return nil }
            return value
        }
        return .init(output:destination,componentCount:receipt.componentCount,record:record,approval:approval)
    }
}
