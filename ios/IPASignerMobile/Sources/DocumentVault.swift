import Foundation
import CryptoKit
import SwiftUI
import UniformTypeIdentifiers
import Darwin

struct VaultFile: Identifiable, Hashable {
    let url: URL
    var id: URL { url }
    var name: String { url.lastPathComponent }
    var suffix: String { url.pathExtension.lowercased() }
    var size: Int64 {
        (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
    }
}

enum VaultError: LocalizedError {
    case unsupported, duplicate, invalidName, tooLarge, unsafeSource
    var errorDescription: String? {
        switch self {
        case .unsupported: return "仅支持 IPA、DEB、ZIP、dylib、bundle 文件。"
        case .duplicate: return "文件已经存在；为保护原始文件，不会自动覆盖。"
        case .invalidName: return "文件名不安全。"
        case .tooLarge: return "文件超过 4 GB 限制。"
        case .unsafeSource: return "文件无法访问或不是普通文件。"
        }
    }
}

@MainActor
final class DocumentVault: ObservableObject {
    @Published private(set) var files: [VaultFile] = []
    @Published private(set) var classifications: [String: String] = [:]
    private var classificationURL: URL { directory.appendingPathComponent(".ipa-classification.json") }
    func classification(_ file: VaultFile) -> String { classifications[file.name] ?? "unclassified" }
    func classify(_ file: VaultFile, as kind: String) {
        guard file.suffix == "ipa", file.url.deletingLastPathComponent() == directory,
              ["unclassified", "user-original", "user-signed", "server-original", "server-signed", "server-external-signed", "local-experimental-signed"].contains(kind) else { return }
        classifications[file.name] = kind
        persistClassifications()
    }
    private func persistClassifications() {
        if let data = try? JSONEncoder().encode(classifications) { try? data.write(to: classificationURL, options: .atomic) }
    }
    /// Resolve the original receipt in the currently observed vault. A missing,
    /// duplicate or reclassified file stays unavailable rather than being replaced.
    func downloadedFile(_ reference: LocalDownloadedFileReference, in scope: [LocalDownloadedFileReference]) -> VaultFile? {
        guard let url = reference.currentURL(in: scope, candidates: files.map { ($0.url, classification($0)) }),
              url.deletingLastPathComponent() == directory else { return nil }
        return files.first { $0.url == url }
    }
    private let allowed = IncomingDocumentPolicy.extensions
    static let maximumSize: Int64 = 4 * 1024 * 1024 * 1024

    let directory: URL

    init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        directory = docs.appendingPathComponent("Imported", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: classificationURL), let saved = try? JSONDecoder().decode([String: String].self, from: data) { classifications = saved }
        refresh()
    }

    func signHistory() throws -> LocalSignHistoryStore {
        let root = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        return LocalSignHistoryStore(file: root.appendingPathComponent("LocalSigningHistory/records.json"))
    }

    func manualPublications() throws -> ManualPublicationStore {
        let history = try signHistory()
        return ManualPublicationStore(directory: history.file.deletingLastPathComponent().appendingPathComponent("pending-manual", isDirectory: true))
    }
    /// Called on the main actor only after matching the generated digest.
    /// Preserve an existing conflicting classification; persist before clearing
    /// the recovery checkpoint. Retrying an identical history entry is safe.
    func finishManualPublication(_ record: LocalSignRecord, file: URL, approval: LocalFileDeletionApproval) throws {
        guard approval.url == file, approval.unchanged, ManualPublicationStore.valid(record), file.deletingLastPathComponent() == directory,
              file.lastPathComponent == record.outputName,
              ["unclassified", "local-experimental-signed"].contains(classification(VaultFile(url: file))) else { throw VaultError.unsafeSource }
        try signHistory().append(record)
        var updated = classifications
        updated[record.outputName] = "local-experimental-signed"
        try JSONEncoder().encode(updated).write(to: classificationURL, options: .atomic)
        classifications = updated
        try manualPublications().remove(record)
        refresh()
    }

    func refresh() {
        let children = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])) ?? []
        files = children.filter {
            allowed.contains($0.pathExtension.lowercased()) &&
            ((try? $0.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]).isRegularFile) == true) &&
            ((try? $0.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false)
        }.map(VaultFile.init).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    @discardableResult
    func importFile(_ external: URL, destinationName: String? = nil) throws -> URL {
        let isScoped = external.startAccessingSecurityScopedResource()
        defer { if isScoped { external.stopAccessingSecurityScopedResource() } }
        guard external.isFileURL else { throw VaultError.unsafeSource }
        let name = destinationName ?? external.lastPathComponent
        guard IncomingDocumentPolicy.allowedName(name),
              URL(fileURLWithPath: name).pathExtension.lowercased() == external.pathExtension.lowercased() else { throw VaultError.invalidName }
        guard IncomingDocumentPolicy.accepts(external) else { throw VaultError.unsupported }
        let values = try external.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink == false else { throw VaultError.unsafeSource }
        guard let size = values.fileSize, size >= 0 && Int64(size) <= Self.maximumSize else { throw VaultError.tooLarge }
        let dest = directory.appendingPathComponent(name, isDirectory: false)
        let temporary = directory.appendingPathComponent(".import-" + UUID().uuidString, isDirectory: false)
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard !FileManager.default.fileExists(atPath: dest.path) else { throw VaultError.duplicate }
        try FileManager.default.copyItem(at: external, to: temporary)
        let copied = try temporary.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey])
        guard copied.isRegularFile == true, copied.isSymbolicLink == false, copied.fileSize == size else {
            throw VaultError.unsafeSource
        }
        // Atomic publication without overwrite, including concurrent WebDAV writes.
        guard link(temporary.path, dest.path) == 0 else {
            if errno == EEXIST { throw VaultError.duplicate }
            throw VaultError.unsafeSource
        }
        classifications.removeValue(forKey: name); persistClassifications()
        refresh()
        return dest
    }

    func delete(_ file: VaultFile) throws {
        guard file.url.deletingLastPathComponent().standardizedFileURL == directory.standardizedFileURL else {
            throw VaultError.unsafeSource
        }
        try FileManager.default.removeItem(at: file.url)
        classifications.removeValue(forKey: file.name); persistClassifications()
        refresh()
    }

    func sha256(_ file: VaultFile) throws -> String {
        let handle = try FileHandle(forReadingFrom: file.url)
        defer { try? handle.close() }
        var digest = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 1024 * 1024) ?? Data()
            if chunk.isEmpty { break }
            digest.update(data: chunk)
        }
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

@MainActor struct LocalFilesView: View {
    @ObservedObject var client: MobileAPIClient
    @ObservedObject var vault: DocumentVault
    @AppStorage("ipaSigner.operationMode") private var operationMode = "server"
    @AppStorage("ipaSigner.allowClientUpload") private var allowClientUpload = false
    @State private var showingImporter = false
    @State private var alertMessage: String?
    @State private var search = ""
    @State private var typeFilter = "all"
    @State private var sortOrder = "name"
    @State private var ipaFilter = "all"
    @State private var selecting = false
    @State private var selection = Set<URL>()
    @State private var uploading = false
    @State private var stopUpload = false
    @State private var completed = 0
    @State private var planned = 0
    @State private var uploaded = 0
    @State private var batchErrors: [String] = []
    @State private var batchMessage: String?
    @State private var confirmUpload = false
    @State private var uploadApprovalEpoch: UUID?
    @State private var pendingDelete: [LocalFileDeletionApproval] = []
    @State private var deletionSkipped = 0
    @ObservedObject private var renewal = LocalRenewalWorkspace.shared
    @State private var confirmDelete = false

    private var visibleFiles: [VaultFile] {
        let filtered = vault.files.filter { file in
            (typeFilter == "all" || file.suffix == typeFilter) &&
            (ipaFilter == "all" || vault.classification(file).hasSuffix("-" + ipaFilter)) &&
            (search.isEmpty || file.name.localizedCaseInsensitiveContains(search))
        }
        if sortOrder == "size" {
            let sized = filtered.map { ($0, $0.size) }
            return sized.sorted { a, b in a.1 == b.1 ? a.0.name.localizedStandardCompare(b.0.name) == .orderedAscending : a.1 > b.1 }.map { $0.0 }
        }
        if sortOrder == "recent" {
            let dated = filtered.map { file in (file, (try? file.url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) }
            return dated.sorted { a, b in a.1 == b.1 ? a.0.name.localizedStandardCompare(b.0.name) == .orderedAscending : a.1 > b.1 }.map { $0.0 }
        }
        return filtered
    }
    private var selectedFiles: [VaultFile] { vault.files.filter { selection.contains($0.url) } }
    private var canUpload: Bool { operationMode == "server" && allowClientUpload }
    private func originalIPA(_ file: VaultFile) -> Bool {
        file.suffix == "ipa" && ["unclassified", "user-original", "server-original"].contains(vault.classification(file))
    }
    private var uploadableFiles: [VaultFile] { selectedFiles.filter(originalIPA) }
    private var totalBytes: Int64 { vault.files.reduce(Int64(0)) { $0 + $1.size } }

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 14) {
                    Label("LOCAL LIBRARY", systemImage: "folder.fill").font(.caption.weight(.semibold)).tracking(1.3)
                    Text("本地文件库").font(.title2.bold())
                    HStack(spacing: 24) {
                        metric("文件", String(vault.files.count))
                        metric("IPA", String(vault.files.filter { $0.suffix == "ipa" }.count))
                        metric("占用空间", ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file))
                    }
                    Text("原始文件独立保留；导入、共享及签名操作不会覆盖原件。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .foregroundStyle(.primary).padding(20).frame(maxWidth: .infinity, alignment: .leading)
                .signerHero()
                .listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 8, trailing: 0)).listRowBackground(Color.clear)
            }
            Section("筛选与排序") {
                Picker("文件类型", selection: $typeFilter) {
                    Text("全部").tag("all")
                    ForEach(["ipa", "deb", "zip", "dylib", "bundle"], id: \.self) { value in Text(value.uppercased()).tag(value) }
                }
                Picker("IPA 分类", selection: $ipaFilter) {
                    Text("全部").tag("all"); Text("原始 IPA").tag("original"); Text("签名 IPA").tag("signed")
                }
                Picker("排序", selection: $sortOrder) {
                    Text("名称").tag("name"); Text("最近修改").tag("recent"); Text("大小").tag("size")
                }
            }.disabled(uploading)
            if selecting {
                Section("批量操作 · 已选 \(selectedFiles.count) 项") {
                    Button { selection.formUnion(visibleFiles.map(\.url)) } label: { SignerActionLabel(title: "选择当前筛选结果", systemImage: "checkmark.circle") }.disabled(uploading)
                    Button { selection.removeAll() } label: { SignerActionLabel(title: "清空选择", systemImage: "xmark.circle") }.disabled(uploading || selection.isEmpty)
                    if !selectedFiles.isEmpty {
                        ShareLink(items: selectedFiles.map(\.url)) { Label("共享所选文件", systemImage: "square.and.arrow.up") }.disabled(uploading)
                    }
                    Button(role: .destructive) { prepareDeletion(selectedFiles) } label: {
                        SignerActionLabel(title: "删除所选文件（\(selectedFiles.count)）", systemImage: "trash")
                    }.disabled(uploading || selectedFiles.isEmpty)
                    if canUpload && !uploadableFiles.isEmpty {
                        Button { uploadApprovalEpoch = client.signingSessionEpoch; confirmUpload = true } label: {
                            SignerActionLabel(title: "上传 \(uploadableFiles.count) 个原始 IPA", systemImage: "arrow.up.doc.fill").frame(maxWidth: .infinity)
                        }.buttonStyle(.borderedProminent).disabled(uploading)
                        if uploadableFiles.count != selectedFiles.count { Text("已签名 IPA 和其他文件不会作为原始 IPA 上传。") .font(.caption).foregroundStyle(.secondary) }
                    }
                }
            }
            if uploading || batchMessage != nil {
                Section("上传结果") {
                    if uploading {
                        ProgressView(value: Double(completed), total: Double(max(planned, 1))) { Text("已处理 \(completed)/\(planned) · 确认入库 \(uploaded)") }
                        Button(signerTitle: "停止后续上传") { stopUpload = true }.disabled(stopUpload)
                        if stopUpload { Text("当前请求结束后停止；已提交的上传不会撤销。") .font(.caption).foregroundStyle(.secondary) }
                    }
                    if let batchMessage { Text(batchMessage).font(.subheadline.weight(.medium)) }
                    ForEach(batchErrors.indices, id: \.self) { i in Text(batchErrors[i]).font(.caption).foregroundStyle(.orange) }
                }
            }
            Section("本地文件（\(visibleFiles.count)/\(vault.files.count)）") {
                if visibleFiles.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "doc.zipper").font(.largeTitle).foregroundStyle(.secondary)
                        Text(vault.files.isEmpty ? "暂无文件" : "无匹配文件").font(.headline)
                        Text(vault.files.isEmpty ? "导入 IPA 或其他受支持的文件" : "尝试调整筛选条件或搜索词").font(.footnote).foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity).padding(.vertical, 28)
                }
                ForEach(visibleFiles) { file in
                    if selecting {
                        Button {
                            if selection.contains(file.url) { selection.remove(file.url) } else { selection.insert(file.url) }
                        } label: {
                            HStack {
                                SignerGlyph(icon: selection.contains(file.url) ? "ActionCheck" : "ActionUnselected").font(.title3).foregroundStyle(selection.contains(file.url) ? Color.accentColor : Color.secondary)
                                fileRow(file)
                            }
                        }.buttonStyle(.plain).disabled(uploading).accessibilityAddTraits(selection.contains(file.url) ? .isSelected : [])
                    } else {
                        NavigationLink { ArchiveDetailView(file: file, vault: vault, client: client) } label: { fileRow(file) }
                        .swipeActions(allowsFullSwipe: false) {
                            Button(role: .destructive) { prepareDeletion([file]) } label: { SignerActionLabel(title: "删除", systemImage: "trash") }.disabled(uploading)
                        }
                    }
                }
            }
        }
        .searchable(text: $search, prompt: "搜索本地文件")
        .onAppear { vault.refresh() }
        .onChange(of: vault.files) { files in selection.formIntersection(files.map(\.url)) }
        .onChange(of: client.signingSessionEpoch) { _ in stopUpload = true; confirmUpload = false; batchMessage = nil; batchErrors = [] }
        .onChange(of: operationMode) { _ in stopUpload = true; confirmUpload = false }
        .onChange(of: allowClientUpload) { enabled in if !enabled { stopUpload = true; confirmUpload = false } }
        .onDisappear { stopUpload = true; confirmUpload = false }
        .navigationTitle("文件工具")
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button(signerTitle: selecting ? "完成" : "选择") { selecting.toggle(); selection.removeAll() }.disabled(uploading)
                Button { showingImporter = true } label: { SignerActionLabel(title: "导入", systemImage: "plus.circle") }.disabled(uploading)
            }
        }
        .fileImporter(isPresented: $showingImporter, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            do {
                let urls = try result.get()
                var count = 0, failures: [String] = []
                for url in urls {
                    do { _ = try vault.importFile(url); count += 1 }
                    catch { failures.append(url.lastPathComponent + ": " + error.localizedDescription) }
                }
                if !failures.isEmpty { alertMessage = "已导入 \(count)/\(urls.count) 项。\n" + failures.joined(separator: "\n") }
            } catch { alertMessage = error.localizedDescription }
        }
        .confirmationDialog("上传所选原始 IPA 至当前私有服务器？", isPresented: $confirmUpload, titleVisibility: .visible) {
            Button("确认上传") {
                guard let epoch = uploadApprovalEpoch else { return }
                Task { await uploadSelected(epoch: epoch) }
            }
        }
        .confirmationDialog("删除本地文件？", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("确认删除", role: .destructive) {
                deleteApproved()
            }
            Button("取消", role: .cancel) { pendingDelete = []; deletionSkipped = 0 }
        } message: { Text("确认删除以下本地文件（不会删除服务器记录）：\n" + pendingDelete.map { $0.url.lastPathComponent }.joined(separator: "\n")) }
        .alert("文件操作结果", isPresented: Binding(get: { alertMessage != nil }, set: { if !$0 { alertMessage = nil } })) {
            Button("确定", role: .cancel) { alertMessage = nil }
        } message: { Text(alertMessage ?? "未知错误") }
    }

    @MainActor private func prepareDeletion(_ files: [VaultFile]) {
        pendingDelete = files.compactMap { LocalFileDeletionApproval.capture($0.url) }
        deletionSkipped = files.count - pendingDelete.count
        if pendingDelete.isEmpty { alertMessage = "文件已变化或无法读取，未删除任何文件。"; return }
        confirmDelete = true
    }
    @MainActor private func deleteApproved() {
        renewal.reload(); vault.refresh()
        let approved = pendingDelete
        var failures: [String] = []
        var removed = 0
        let protectedNames = Set(renewal.plans.map { $0.sourceName.lowercased() })
        for approval in approved {
            let name = approval.url.lastPathComponent
            guard let file = vault.files.first(where: { $0.url == approval.url }), approval.unchanged else {
                failures.append(name + "：文件已变化，已跳过"); continue
            }
            if file.suffix == "ipa" && (!renewal.plansReadable || renewal.busy || LocalDeviceInstaller.shared.busy || protectedNames.contains(name.lowercased())) {
                failures.append(name + "：续期源正在使用或无法核对，已保留"); continue
            }
            do { try vault.delete(file); removed += 1; selection.remove(file.url) }
            catch { failures.append(name + "：" + error.localizedDescription) }
        }
        alertMessage = "已删除 \(removed)/\(approved.count + deletionSkipped) 项；未删除 \(failures.count + deletionSkipped) 项。" +
            (failures.isEmpty ? "" : "\n" + failures.joined(separator: "\n"))
        pendingDelete = []; deletionSkipped = 0
    }
    private func metric(_ name: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(value).font(.system(.headline, design: .rounded)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.75)
            Text(name).font(.caption2).foregroundStyle(.secondary)
        }
    }
    private func fileRow(_ file: VaultFile) -> some View {
        HStack(spacing: 12) {
            Image(systemName: file.suffix == "ipa" ? "apps.iphone" : file.suffix == "dylib" ? "puzzlepiece.extension" : "doc.zipper")
                .font(.title3).foregroundStyle(Color.accentColor).frame(width: 44, height: 44)
                .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 12))
            VStack(alignment: .leading, spacing: 4) {
                Text(file.name).font(.subheadline.weight(.medium)).lineLimit(2).foregroundStyle(.primary)
                HStack(spacing: 6) {
                    Text(file.suffix.uppercased()).font(.caption2.weight(.semibold))
                    Text(ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file)).font(.caption2)
                }.foregroundStyle(.secondary)
                if file.suffix == "ipa" { Text(ServerSyncPolicy.classificationLabel(vault.classification(file))).font(.caption2).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 0)
        }.padding(.vertical, 3)
    }
    @MainActor private func uploadSelected(epoch: UUID) async {
        guard canUpload, !uploading, epoch == client.signingSessionEpoch else { return }
        let files = uploadableFiles
        guard !files.isEmpty else { return }
        uploading = true; stopUpload = false; completed = 0; uploaded = 0; planned = files.count
        batchErrors = []; batchMessage = nil
        defer { uploading = false }
        for file in files {
            guard !Task.isCancelled, !stopUpload, canUpload, epoch == client.signingSessionEpoch else { break }
            guard vault.files.contains(file), originalIPA(file) else {
                completed += 1; batchErrors.append(file.name + "：文件已变化，未上传"); continue
            }
            do {
                _ = try await client.uploadOriginalIPA(file.url, expectedEpoch: epoch)
                guard epoch == client.signingSessionEpoch else { break }
                uploaded += 1
                selection.remove(file.url)
            } catch {
                guard epoch == client.signingSessionEpoch else { break }
                batchErrors.append(file.name + "：" + error.localizedDescription)
                // Do not automatically replay a request whose server-side outcome is unknown.
            }
            completed += 1
        }
        if epoch != client.signingSessionEpoch { batchMessage = "服务器已切换；旧会话上传结果请在原服务器核对，不会继续提交。"; return }
        batchMessage = "确认入库 \(uploaded)/\(planned)；未确认 \(completed-uploaded)，未处理 \(planned-completed)。"
    }
}
