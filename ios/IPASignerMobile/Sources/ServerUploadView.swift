import SwiftUI
import UniformTypeIdentifiers

struct ServerUploadView: View {
    @ObservedObject var client: MobileAPIClient
    @ObservedObject var vault: DocumentVault
    @State private var importer = false
    @State private var externalImport = false
    @State private var kind: ServerArtifactKind = .original
    @State private var entries: [ServerLibraryItem] = []
    @State private var cursor: String?
    @State private var query = ""
    @State private var libraryError: String?
    @State private var loadingLibrary = false
    @State private var loadedEpoch: UUID?
    @State private var libraryGeneration = UUID()
    @State private var uploading = false
    @State private var stopAfterCurrent = false
    @State private var results: [String] = []
    @State private var uploadedOriginals: [ServerLibraryItem] = []
    @State private var uploadEpoch: UUID?
    @State private var completed = 0
    @State private var total = 0
    @State private var pending: [URL] = []
    @State private var pendingStates: [String: ShareUploadLedger.Entry] = [:]
    @State private var pendingMessage: String?
    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 12) {
                    Label("SERVER LIBRARY", systemImage: "icloud.and.arrow.up").font(.caption.weight(.semibold)).tracking(1.4)
                    Text("服务器文件").font(.title2.bold())
                    Text("原始 IPA 直接提交至服务器。签名与产物均由服务器管理，不导入单机文件库。")
                        .font(.subheadline).foregroundStyle(.secondary)
                    Button { externalImport = false; importer = true } label: { SignerActionLabel(title: "选择 IPA 文件", icon: "ActionUpload").frame(maxWidth: .infinity) }
                        .buttonStyle(.borderedProminent).tint(.accentColor).disabled(uploading || client.catalog == nil)
                    Button { externalImport = true; importer = true } label: { SignerActionLabel(title: "导入外部已签名 IPA", icon: "ActionArchive").frame(maxWidth: .infinity) }
                        .buttonStyle(.bordered).disabled(uploading || client.catalog == nil)
                }.padding(20).foregroundStyle(.primary).frame(maxWidth: .infinity, alignment: .leading)
                    .signerHero()
                    .listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 8, trailing: 0)).listRowBackground(Color.clear)
            }
            if uploading { Section("上传进度") { ProgressView(value: Double(completed), total: Double(max(total, 1))); Text("已处理 \(completed)/\(total) 项").font(.caption); Button { stopAfterCurrent = true } label: { SignerActionLabel(title:"停止后续上传",icon:"ActionClose") }.disabled(stopAfterCurrent) } }
            if client.catalog == nil { Section { Text("先通过 APP 登录并同步服务器应用清单。").foregroundStyle(.secondary) } }
            librarySection
            if !pending.isEmpty {
                Section("待上传 / 未确认文件") {
                    ForEach(pending, id: \.self) { file in
                        let state = pendingStates[file.deletingLastPathComponent().lastPathComponent]?.state ?? "queued"
                        VStack(alignment: .leading, spacing: 6) {
                            Text(file.lastPathComponent).font(.headline)
                            Text(state == "queued" ? "等待上传" : state == "confirmed" ? "服务器已确认" : "提交结果待核对").font(.caption).foregroundStyle(.secondary)
                            ShareLink(item: file) { Label("导出保留的原文件", systemImage: "square.and.arrow.up") }
                        }
                    }
                    Button(signerTitle: "刷新待处理清单") { reloadPending() }
                    Text("结果不明时不会自动重传或转入单机模式。可导出原文件，核对服务器后重新选择上传。") .font(.caption).foregroundStyle(.secondary)
                }
            }
            if let pendingMessage { Section { Text(pendingMessage).font(.caption) } }
            if uploadEpoch == client.signingSessionEpoch && !uploadedOriginals.isEmpty {
                Section("上传成功 · 直接签名") {
                    ForEach(uploadedOriginals) { item in
                        NavigationLink { ServerArtifactDetail(item: item, kind: .original, client: client, vault: vault, sourceEpoch: client.signingSessionEpoch) } label: {
                            SignerSettingsRow(title: item.title + " v" + item.version, symbol: "signature", subtitle: "选择配置与签名参数")
                        }
                    }
                }
            }
            if !results.isEmpty { Section("本次上传结果") { ForEach(Array(results.enumerated()), id: \.offset) { Text($0.element).font(.subheadline) } } }
        }
        .navigationTitle("文件").searchable(text: $query, prompt: "应用名称、Bundle ID 或版本")
        .onSubmit(of: .search) { Task { await loadLibrary(reset: true) } }
        .task(id: client.signingSessionEpoch) { entries = []; cursor = nil; loadedEpoch = nil; await loadLibrary(reset: true) }
        .onChange(of: kind) { _ in Task { await loadLibrary(reset: true) } }
        .onChange(of: client.catalog != nil) { ready in if ready { Task { await loadLibrary(reset: true) } } else { entries = []; cursor = nil; loadedEpoch = nil } }
        .onAppear { reloadPending(); if loadedEpoch == client.signingSessionEpoch { Task { await loadLibrary(reset: true) } } }
        .onChange(of: client.lastSnapshot?.fetchedAt) { _ in reloadPending() }
        .refreshable { reloadPending(); await client.refresh(); await loadLibrary(reset: true) }
        .fileImporter(isPresented: $importer, allowedContentTypes: [UTType(filenameExtension: "ipa") ?? .data], allowsMultipleSelection: true) { response in
            switch response {
            case .success(let urls): let external = externalImport; Task { await upload(urls, external: external); await loadLibrary(reset: true) }
            case .failure(let error): results = [error.localizedDescription]
            }
        }
    }
    @ViewBuilder private var librarySection: some View {
        Section("服务器文件库") {
            Picker("分类", selection: $kind) { ForEach(ServerArtifactKind.allCases) { item in Text(item.label).tag(item) } }.pickerStyle(.segmented)
            if loadingLibrary { ProgressView("正在读取…") }
            if let libraryError { Text(libraryError).font(.caption).foregroundStyle(.orange) }
            if entries.isEmpty && !loadingLibrary { Text("暂无可显示的文件，或尚未登录。").foregroundStyle(.secondary) }
            if loadedEpoch == client.signingSessionEpoch {
                ForEach(entries) { item in
                    NavigationLink { ServerArtifactDetail(item: item, kind: kind, client: client, vault: vault, sourceEpoch: client.signingSessionEpoch) } label: {
                        VStack(alignment: .leading, spacing: 5) {
                            SignerSettingsRow(title: item.title, symbol: kind.symbol, value: "v" + item.version, subtitle: item.bundle_id)
                            if !item.fileSummary.isEmpty { Text(item.fileSummary).font(.caption2).foregroundStyle(.secondary).lineLimit(2) }
                        }
                    }
                }
                if cursor != nil { Button(signerTitle: "加载更多") { Task { await loadLibrary(reset: false) } }.disabled(loadingLibrary) }
            }
        }
    }
    @MainActor private func loadLibrary(reset: Bool) async {
        guard client.catalog != nil else { return }
        let epoch = client.signingSessionEpoch, requestedKind = kind, search = query
        if !reset && loadingLibrary { return }
        if reset { entries = []; cursor = nil; loadedEpoch = nil; libraryGeneration = UUID() }
        let generation = libraryGeneration
        loadingLibrary = true; defer { if generation == libraryGeneration { loadingLibrary = false } }; libraryError = nil
        do {
            let filter: ServerLibraryFilter? = client.apiContract?.supports("library_filters_v1") == true ? .init() : nil
            let page = try await client.syncLibrary(kind: requestedKind, after: reset ? nil : cursor, search: search, filter: filter)
            guard generation == libraryGeneration, epoch == client.signingSessionEpoch, requestedKind == kind, query == search else { return }
            let existing = Set(entries.map(\.id)); entries += page.items.filter { !existing.contains($0.id) && (requestedKind != .original || $0.file_state != "MISSING") }
            cursor = page.next_cursor; loadedEpoch = epoch
        } catch { if generation == libraryGeneration, epoch == client.signingSessionEpoch { libraryError = error.localizedDescription } }
    }
    private func reloadPending() {
        do {
            let root = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            pendingStates = try ShareUploadLedger(file: root.appendingPathComponent("ServerMetadata/share-uploads.json")).load()
            pending = try SharedImportQueue.readyFiles(in: SharedImportQueue.inbox()).filter { $0.pathExtension.lowercased() == "ipa" }
            pendingMessage = nil
        } catch { pendingMessage = "待处理清单无法读取；未删除原文件。" }
    }
    @MainActor private func upload(_ urls: [URL], external: Bool) async {
        guard !uploading, client.catalog != nil else { return }
        guard (1...10).contains(urls.count), Set(urls).count == urls.count else { results = ["每批选择 1–10 个不同的 IPA 文件。"]; return }
        let epoch = client.signingSessionEpoch
        uploading = true; stopAfterCurrent = false; completed = 0; total = urls.count; results = []; uploadedOriginals = []; uploadEpoch = epoch
        defer { uploading = false }
        for url in urls {
            guard !Task.isCancelled, !stopAfterCurrent, epoch == client.signingSessionEpoch else { break }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                if external {
                    let receipt = try await client.uploadExternalIPA(url)
                    guard epoch == client.signingSessionEpoch else { break }
                    results.append(url.lastPathComponent + (receipt.state == "EXISTING_UNVERIFIED" ? " · 已存在（未验签）" : " · 已保存（未验签）"))
                } else {
                    let receipt = try await client.uploadOriginalIPA(url, expectedEpoch: epoch)
                    guard epoch == client.signingSessionEpoch else { break }
                    uploadedOriginals.append(ServerLibraryItem(id: receipt.id, title: receipt.title, bundle_id: receipt.bundleId, version: receipt.version))
                    results.append("已入库 · " + receipt.title + " v" + receipt.version)
                }
            } catch {
                if epoch == client.signingSessionEpoch { results.append(url.lastPathComponent + " · 未确认，请核对服务器：" + error.localizedDescription); stopAfterCurrent = true }
                else { break }
            }
            completed += 1
        }
        if epoch == client.signingSessionEpoch && completed < total { results.append("其余 \(total-completed) 项未提交，请核对后重新选择。") }
    }
}
