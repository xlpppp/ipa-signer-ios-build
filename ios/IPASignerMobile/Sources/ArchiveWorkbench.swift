import Foundation
import SwiftUI
import ZIPFoundation

struct ArchiveItem: Identifiable {
    let path: String
    let size: UInt64
    let kind: String
    var id: String { path }
}

struct ArchiveInspection {
    let entries: [ArchiveItem]
    let bundleID: String?
    let title: String?
    let version: String?
    let build: String?
    let extensionIDs: [String]
    let warnings: [String]
}

enum ArchiveGuardError: LocalizedError {
    case malformed, suspicious, tooManyEntries, missingApp
    var errorDescription: String? {
        switch self {
        case .malformed: return "压缩包无法安全读取。"
        case .suspicious: return "发现可疑路径、符号链接或过大压缩比，已停止扫描。"
        case .tooManyEntries: return "文件条目过多。"
        case .missingApp: return "IPA 没有唯一的主 App。"
        }
    }
}

enum ArchiveWorkbench {
    private static let maxEntries = 20_000
    private static let maxExpanded: UInt64 = 8 * 1024 * 1024 * 1024
    private static let maxPlist: UInt64 = 4 * 1024 * 1024

    static func safePath(_ path: String) -> Bool {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\\"),
              !path.unicodeScalars.contains(where: { $0.value < 32 }) else { return false }
        let segments = path.split(separator: "/", omittingEmptySubsequences: false)
        return !segments.contains("..") && !segments.contains(".") && !segments.contains("")
            || (path.hasSuffix("/") && !segments.dropLast().contains(where: { $0 == ".." || $0 == "." || $0.isEmpty }))
    }

    static func inspect(_ url: URL) throws -> ArchiveInspection {
        guard let archive = try? Archive(url: url, accessMode: .read) else { throw ArchiveGuardError.malformed }
        var entries: [ArchiveItem] = []
        var expanded: UInt64 = 0
        var seen = Set<String>()
        var mainPlists: [String] = []
        var extensionPlists: [String] = []
        for entry in archive {
            guard entries.count < maxEntries else { throw ArchiveGuardError.tooManyEntries }
            guard safePath(entry.path), seen.insert(entry.path.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))).inserted,
                  entry.type != .symlink else { throw ArchiveGuardError.suspicious }
            let size = UInt64(entry.uncompressedSize)
            guard size <= maxExpanded, expanded <= maxExpanded - size else { throw ArchiveGuardError.suspicious }
            expanded += size
            let kind = entry.type == .directory ? "目录" : "文件"
            entries.append(ArchiveItem(path: entry.path, size: size, kind: kind))
            let segments = entry.path.split(separator: "/").map(String.init)
            if segments.count == 3 && segments[0] == "Payload" && segments[1].hasSuffix(".app") && segments[2] == "Info.plist" {
                mainPlists.append(entry.path)
            }
            if segments.count >= 5 && segments.last == "Info.plist" && segments[segments.count - 2].hasSuffix(".appex") {
                extensionPlists.append(entry.path)
            }
        }
        guard url.pathExtension.lowercased() != "ipa" || mainPlists.count == 1 else {
            throw ArchiveGuardError.missingApp
        }
        func readPlist(_ path: String) -> [String: Any]? {
            guard let entry = archive[path], UInt64(entry.uncompressedSize) <= maxPlist else { return nil }
            var data = Data()
            do {
                _ = try archive.extract(entry) { chunk in
                    guard data.count + chunk.count <= Int(maxPlist) else { throw ArchiveGuardError.suspicious }
                    data.append(chunk)
                }
                return try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            } catch { return nil }
        }
        let main = mainPlists.first.flatMap(readPlist)
        let extensions = extensionPlists.compactMap(readPlist).compactMap { $0["CFBundleIdentifier"] as? String }
        let bundleID = main?["CFBundleIdentifier"] as? String
        var warnings: [String] = []
        if url.pathExtension.lowercased() == "ipa" {
            guard let bundleID, !bundleID.isEmpty, extensions.count == extensionPlists.count,
                  extensions.allSatisfy({ !$0.isEmpty }), Set([bundleID] + extensions).count == extensions.count + 1 else {
                throw ArchiveGuardError.malformed
            }
            if extensions.contains(where: { !$0.hasPrefix(bundleID + ".") }) {
                warnings.append("存在非主 Bundle ID 后缀扩展，须单独审核组件映射。")
            }
        }
        return ArchiveInspection(entries: entries,
                                 bundleID: bundleID,
                                 title: main?["CFBundleDisplayName"] as? String ?? main?["CFBundleName"] as? String,
                                 version: main?["CFBundleShortVersionString"] as? String,
                                 build: main?["CFBundleVersion"] as? String,
                                 extensionIDs: extensions, warnings: warnings)
    }

    /// Returns existing dylibs inside a verified IPA, without executing them.
    static func embeddedLibraries(_ ipa: URL) throws -> [String] {
        guard ipa.pathExtension.lowercased() == "ipa" else { throw ArchiveGuardError.malformed }
        let report = try inspect(ipa)
        return Array(report.entries.filter {
            $0.kind == "文件" && $0.path.hasPrefix("Payload/") && $0.path.hasSuffix(".dylib")
                && $0.size <= UInt64(MachODependencies.maximumBytes)
        }.prefix(250).map(\.path))
    }

    static func readEmbeddedDependencies(_ ipa: URL, binaryPath: String) throws -> [MachODependency] {
        guard try embeddedLibraries(ipa).contains(binaryPath),
              let archive = try? Archive(url: ipa, accessMode: .read),
              let entry = archive[binaryPath],
              UInt64(entry.uncompressedSize) <= UInt64(MachODependencies.maximumBytes) else {
            throw ArchiveGuardError.suspicious
        }
        var data = Data()
        _ = try archive.extract(entry) { chunk in
            guard data.count <= MachODependencies.maximumBytes - chunk.count else {
                throw MachOPlanError.fileTooLarge
            }
            data.append(chunk)
        }
        return try MachODependencies.inspect(data)
    }

    /// Classify direct dylib loads without executing any code. This does not
    /// claim that dyld can resolve @rpath or that a bundled library is signed.
    static func auditEmbeddedDependencies(_ ipa: URL, binaryPath: String) throws -> [LinkageFinding] {
        let files = Set(try inspect(ipa).entries.filter { $0.kind == "文件" }.map(\.path))
        let dependencies = try readEmbeddedDependencies(ipa, binaryPath: binaryPath)
        return IPALinkageAudit.examine(binaryPath: binaryPath,
                                       availableFiles: files, dependencies: dependencies)
    }

    /// Changes only the named dylib's existing load command in an unsigned
    /// staging copy. Never edits the source or any provisioning profile.
    static func stageEmbeddedDependency(_ source: URL, binaryPath: String, old: String,
                                        new: String, destination: URL) throws {
        guard source.standardizedFileURL != destination.standardizedFileURL,
              try embeddedLibraries(source).contains(binaryPath),
              !FileManager.default.fileExists(atPath: destination.path) else {
            throw ArchiveGuardError.suspicious
        }
        let temp = destination.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".ipa.tmp")
        try FileManager.default.copyItem(at: source, to: temp)
        defer { try? FileManager.default.removeItem(at: temp) }
        let zip = try Archive(url: temp, accessMode: .update)
        guard let entry = zip[binaryPath],
              UInt64(entry.uncompressedSize) <= UInt64(MachODependencies.maximumBytes) else {
            throw ArchiveGuardError.suspicious
        }
        var bytes = Data()
        _ = try zip.extract(entry) { chunk in
            guard bytes.count <= MachODependencies.maximumBytes - chunk.count else {
                throw MachOPlanError.fileTooLarge
            }
            bytes.append(chunk)
        }
        let rewritten = try MachODependencies.stageReplacement(bytes, old: old, new: new)
        try zip.remove(entry)
        _ = try zip.addEntry(with: binaryPath, type: .file,
                             uncompressedSize: Int64(rewritten.count), compressionMethod: .deflate) { position, size in
            let start = Int(position)
            guard start >= 0, start < rewritten.count, size > 0 else { return Data() }
            return rewritten.subdata(in: start..<min(start + size, rewritten.count))
        }
        _ = try inspect(temp)
        let current = try readEmbeddedDependencies(temp, binaryPath: binaryPath)
        guard current.contains(where: { $0.path == new }),
              !current.contains(where: { $0.path == old }) else {
            throw ArchiveGuardError.malformed
        }
        try FileManager.default.moveItem(at: temp, to: destination)
    }

    /// Atomically edit existing load-command strength/path inside ONE embedded
    /// dylib. Never inject a new library, alter profiles, or mark IPA signed.
    static func stageEmbeddedLoadEdits(_ source: URL, binaryPath: String,
                                       edits: [MachOLoadEdit], destination: URL) throws {
        guard source.standardizedFileURL != destination.standardizedFileURL,
              !FileManager.default.fileExists(atPath: destination.path),
              try embeddedLibraries(source).contains(binaryPath) else {
            throw ArchiveGuardError.suspicious
        }
        let temp = destination.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".ipa.tmp")
        try FileManager.default.copyItem(at: source, to: temp)
        defer { try? FileManager.default.removeItem(at: temp) }
        let zip = try Archive(url: temp, accessMode: .update)
        guard let entry = zip[binaryPath],
              UInt64(entry.uncompressedSize) <= UInt64(MachODependencies.maximumBytes) else {
            throw ArchiveGuardError.suspicious
        }
        var bytes = Data()
        _ = try zip.extract(entry) { chunk in
            guard bytes.count <= MachODependencies.maximumBytes - chunk.count else {
                throw MachOPlanError.fileTooLarge
            }
            bytes.append(chunk)
        }
        let rewritten = try MachODependencies.stageLoadEdits(bytes, edits: edits)
        try zip.remove(entry)
        _ = try zip.addEntry(with: binaryPath, type: .file,
                             uncompressedSize: Int64(rewritten.count), compressionMethod: .deflate) { position, size in
            let start = Int(position)
            guard start >= 0, start < rewritten.count, size > 0 else { return Data() }
            return rewritten.subdata(in: start..<min(start + size, rewritten.count))
        }
        _ = try inspect(temp)
        let after = try readEmbeddedDependencies(temp, binaryPath: binaryPath)
        for edit in edits {
            guard after.contains(where: { $0.path == edit.newPath &&
                   (edit.kind == .preserve || $0.command == (edit.kind == .weak ? "WEAK" : "LOAD")) }) else {
                throw ArchiveGuardError.malformed
            }
        }
        try FileManager.default.moveItem(at: temp, to: destination)
    }

    /// Stage up to 20 local dylibs and add new load commands to the main App.
    /// Only verifiable Mach-O header slack is used; the resulting IPA is UNSIGNED.
    static func stagePluginInjection(_ source: URL, pluginFiles: [URL],
                                     weakNames: Set<String>, destination: URL) throws {
        guard source.pathExtension.lowercased() == "ipa",
              source.standardizedFileURL != destination.standardizedFileURL,
              !FileManager.default.fileExists(atPath: destination.path),
              !pluginFiles.isEmpty, pluginFiles.count <= 20 else {
            throw ArchiveGuardError.suspicious
        }
        let report = try inspect(source)
        guard let mainPlist = report.entries.map(\.path).first(where: { path in
            let parts = path.split(separator: "/")
            return parts.count == 3 && parts[0] == "Payload" && parts[1].hasSuffix(".app")
                && parts[2] == "Info.plist"
        }) else { throw ArchiveGuardError.missingApp }
        let appRoot = String(mainPlist.dropLast("Info.plist".count))
        guard let archive = try? Archive(url: source, accessMode: .read),
              let infoEntry = archive[mainPlist], UInt64(infoEntry.uncompressedSize) <= maxPlist else {
            throw ArchiveGuardError.malformed
        }
        var plist = Data()
        _ = try archive.extract(infoEntry) { data in
            guard plist.count <= Int(maxPlist) - data.count else { throw ArchiveGuardError.suspicious }
            plist.append(data)
        }
        guard let info = try PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any],
              let executable = info["CFBundleExecutable"] as? String,
              !executable.isEmpty, !executable.contains("/"), !executable.contains("\\") else {
            throw ArchiveGuardError.malformed
        }
        let binaryPath = appRoot + executable
        guard let binary = archive[binaryPath],
              binary.uncompressedSize > 0,
              UInt64(binary.uncompressedSize) <= UInt64(MachODependencies.maximumBytes) else {
            throw ArchiveGuardError.malformed
        }
        var executableBytes = Data()
        _ = try archive.extract(binary) { data in
            guard executableBytes.count <= MachODependencies.maximumBytes - data.count else {
                throw MachOPlanError.fileTooLarge
            }
            executableBytes.append(data)
        }
        let already = Set(report.entries.filter {
            $0.path.hasPrefix(appRoot + "Frameworks/") && $0.path.hasSuffix(".dylib")
        }.map { String($0.path.dropFirst((appRoot + "Frameworks/").count)) })
        var staging: [StagedDylib] = []
        var totalPluginBytes: Int64 = 0
        for url in pluginFiles {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true,
                  let length = values.fileSize, length > 0,
                  length <= MachODependencies.maximumBytes else {
                throw PluginBundleError.invalidLibrary
            }
            guard totalPluginBytes <= 256 * 1024 * 1024 - Int64(length) else {
                throw PluginBundleError.totalSizeExceeded
            }
            totalPluginBytes += Int64(length)
            let name = url.lastPathComponent
            guard MachOPluginInjector.safePluginName(name) else { throw PluginBundleError.invalidLibrary }
            staging.append(StagedDylib(name: name, data: try Data(contentsOf: url),
                                       weak: weakNames.contains(name)))
        }
        guard weakNames.isSubset(of: Set(staging.map(\.name))) else {
            throw PluginBundleError.invalidLibrary
        }
        let ordered = try PluginBundlePlan.order(staging, existingNames: already)
        let requests = try ordered.map { try PluginLoadRequest(
            path: MachOPluginInjector.loadPath(for: $0.name), weak: $0.weak) }
        let patched = try MachOPluginInjector.stage(executableBytes, requests: requests)
        let temp = destination.deletingLastPathComponent()
            .appendingPathComponent(UUID().uuidString + ".ipa.tmp")
        try FileManager.default.copyItem(at: source, to: temp)
        defer { try? FileManager.default.removeItem(at: temp) }
        let target = try Archive(url: temp, accessMode: .update)
        guard let entry = target[binaryPath] else { throw ArchiveGuardError.malformed }
        try target.remove(entry)
        _ = try target.addEntry(with: binaryPath, type: .file,
                                uncompressedSize: Int64(patched.count), compressionMethod: .deflate) { position, count in
            let start = Int(position)
            guard start >= 0, start < patched.count, count > 0 else { return Data() }
            return patched.subdata(in: start..<min(patched.count, start + count))
        }
        for library in ordered {
            let path = appRoot + "Frameworks/" + library.name
            guard target[path] == nil else { throw PluginBundleError.duplicateName }
            _ = try target.addEntry(with: path, type: .file,
                                    uncompressedSize: Int64(library.data.count), compressionMethod: .deflate) { position, count in
                let start = Int(position)
                guard start >= 0, start < library.data.count, count > 0 else { return Data() }
                return library.data.subdata(in: start..<min(library.data.count, start + count))
            }
        }
        let after = try inspect(temp)
        guard after.bundleID == report.bundleID,
              ordered.allSatisfy({ name in after.entries.contains(where: { $0.path == appRoot + "Frameworks/" + name.name }) }) else {
            throw ArchiveGuardError.malformed
        }
        guard !FileManager.default.fileExists(atPath: destination.path) else { throw VaultError.duplicate }
        try FileManager.default.moveItem(at: temp, to: destination)
    }

    /// Repack only a staging copy. It is deliberately NOT a signed IPA.
    /// Signing and entitlement authorization remain server-side.
    static func stageDisplayName(_ source: URL, title: String, destination: URL) throws {
        let safeTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !safeTitle.isEmpty, safeTitle.count <= 80,
              !safeTitle.unicodeScalars.contains(where: { $0.value < 32 }),
              source.standardizedFileURL != destination.standardizedFileURL else {
            throw ArchiveGuardError.suspicious
        }
        let original = try inspect(source)
        guard source.pathExtension.lowercased() == "ipa", original.bundleID != nil else { throw ArchiveGuardError.malformed }
        let temp = destination.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".tmp")
        try FileManager.default.copyItem(at: source, to: temp)
        defer { try? FileManager.default.removeItem(at: temp) }
        do {
            let archive = try Archive(url: temp, accessMode: .update)
            guard let plistPath = original.entries.map(\.path).first(where: { path in
                let parts = path.split(separator: "/")
                return parts.count == 3 && parts[0] == "Payload" && parts[1].hasSuffix(".app") && parts[2] == "Info.plist"
            }), let entry = archive[plistPath], UInt64(entry.uncompressedSize) <= maxPlist else {
                throw ArchiveGuardError.missingApp
            }
            var raw = Data()
            _ = try archive.extract(entry) { raw.append($0) }
            guard var info = try PropertyListSerialization.propertyList(from: raw, format: nil) as? [String: Any] else {
                throw ArchiveGuardError.malformed
            }
            info["CFBundleDisplayName"] = safeTitle
            info["CFBundleName"] = safeTitle
            let data = try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)
            try archive.remove(entry)
            _ = try archive.addEntry(with: plistPath, type: .file, uncompressedSize: Int64(data.count), compressionMethod: .deflate) { position, size in
                let start = Int(position)
                guard start >= 0, start < data.count, size > 0 else { return Data() }
                return data.subdata(in: start..<min(start + size, data.count))
            }
            _ = try inspect(temp)
            guard !FileManager.default.fileExists(atPath: destination.path) else { throw VaultError.duplicate }
            try FileManager.default.moveItem(at: temp, to: destination)
        } catch { throw error }
    }
}

struct ArchiveDetailView: View {
    let file: VaultFile
    @ObservedObject var vault: DocumentVault
    // The standalone file detail has no server client and never uploads.
    var client: MobileAPIClient? = nil
    var expectedFile: LocalFileDeletionApproval? = nil
    @State private var openedFile: LocalFileDeletionApproval?
    @State private var didOpen = false
    @Environment(\.scenePhase) private var phase
    @AppStorage("ipaSigner.operationMode") private var operationMode = "server"
    @AppStorage("ipaSigner.allowClientUpload") private var allowClientUpload = false
    @State private var uploading = false
    @State private var success: String?
    @State private var info: ArchiveInspection?
    @State private var error: String?
    @State private var digest: String?
    @State private var debMembers: [DebMember] = []
    @State private var debControl: DebControlInfo?
    @State private var debNote: String?
    @State private var editName = ""
    @State private var staging = false
    private var fileCurrent: Bool {
        openedFile?.unchanged == true && vault.files.contains(where: { $0.url == file.url })
    }

    var body: some View {
        List {
            if fileCurrent {
                Section("文件") {
                    LabeledContent("名称", value: file.name)
                    LabeledContent("大小", value: ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file))
                    ShareLink(item: file.url) { Label("共享原始文件", systemImage: "square.and.arrow.up") }
                    if file.suffix == "ipa" {
                        LabeledContent("归类", value: ServerSyncPolicy.classificationLabel(vault.classification(file)))
                        Menu("标记导入 IPA 类型") {
                            Button(signerTitle: "原始 IPA") { if fileCurrent { vault.classify(file, as: "user-original") } }
                            Button(signerTitle: "已签名 IPA（用户标记，未验签）") { if fileCurrent { vault.classify(file, as: "user-signed") } }
                        }
                    }
                    if let client, file.suffix == "ipa" && operationMode == "server" && allowClientUpload {
                        Button(signerTitle: "上传 IPA 至私有签名平台") {
                            Task {
                                guard !uploading, fileCurrent else { return }
                                uploading = true
                                defer { uploading = false }
                                do {
                                    let receipt = try await client.uploadOriginalIPA(file.url)
                                    if fileCurrent { success = "已确认入库：\(receipt.title) · \(receipt.version)" }
                                } catch { self.error = error.localizedDescription }
                            }
                        }.disabled(uploading)
                        if uploading { ProgressView("正在上传…") }
                        if let success { Text(success).font(.caption).foregroundStyle(.secondary) }
                    }
                    Button(signerTitle: "计算 SHA-256") {
                        do {
                            guard fileCurrent else { throw VaultError.unsafeSource }
                            let computed = try vault.sha256(file)
                            guard fileCurrent else { throw VaultError.unsafeSource }
                            digest = computed
                        } catch { digest = nil; self.error = error.localizedDescription }
                    }
                    if let digest { Text(digest).font(.caption2.monospaced()).textSelection(.enabled) }
                }
                if (client == nil || operationMode == "standalone"), file.suffix == "ipa",
                   vault.classification(file) == "local-experimental-signed", let openedFile {
                    LocalArtifactPublicationSection(file: file, vault: vault, expectedFile: openedFile)
                }
                if file.suffix == "ipa" || file.suffix == "zip" {
                    if let info {
                        Section("应用结构") {
                            LabeledContent("Bundle ID", value: info.bundleID ?? "未知")
                            LabeledContent("名称", value: info.title ?? "未知")
                            LabeledContent("版本", value: info.version ?? "未知")
                            LabeledContent("Build", value: info.build ?? "未知")
                            LabeledContent("扩展数", value: String(info.extensionIDs.count))
                            ForEach(info.extensionIDs, id: \.self) { Text($0).font(.caption.monospaced()) }
                            ForEach(info.warnings, id: \.self) { Text($0).font(.caption).foregroundStyle(.orange) }
                            if (client == nil || operationMode == "standalone"), file.suffix == "ipa", let main = info.bundleID {
                                NavigationLink("本地描述文件匹配与签名准备") {
                                    LocalSigningReviewView(ids: [main] + info.extensionIDs, sourceIPA: file.url, vault: vault)
                                }
                            }
                        }
                        Section("压缩包条目（\(info.entries.count)）") {
                            ForEach(info.entries.prefix(150)) { entry in
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(entry.path).font(.caption.monospaced()).lineLimit(2)
                                    Text(ByteCountFormatter.string(fromByteCount: Int64(entry.size), countStyle: .file))
                                        .font(.caption2).foregroundStyle(.secondary)
                                }
                            }
                            if info.entries.count > 150 { Text("仅展示前 150 项").font(.caption) }
                        }
                        if file.suffix == "ipa" {
                            Section("插件注入与依赖管理") {
                                NavigationLink("选择多个 dylib 并生成待重签 IPA") {
                                    IPAPluginInjectionView(file: file, vault: vault)
                                }
                                Text("仅在主程序 Mach-O 有可验证零填充空间时注入；不覆盖原 IPA，所有组件仍需合法重签。")
                                    .font(.caption2).foregroundStyle(.orange)
                            }
                            Section("内嵌动态库依赖") {
                                NavigationLink("检查 / 编辑 IPA 内 dylib 加载路径") {
                                    IPADependencyEditorView(file: file, vault: vault)
                                }
                            }
                            Section("生成未签名编辑副本") {
                                TextField("新的应用显示名称", text: $editName)
                                Button(signerTitle: "生成待重签 IPA") { stageCopy() }
                                    .disabled(editName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || staging)
                                Text("编辑会使原有代码签名失效。仅生成新的待重签文件，不能直接安装；需要服务器使用合法 Profile 重签。")
                                    .font(.footnote).foregroundStyle(.orange)
                            }
                        }
                    }
                } else if file.suffix == "dylib" {
                    Section("动态库依赖") {
                        NavigationLink("查看与编辑 Mach-O 加载依赖") {
                            MachODependencyEditorView(file: file, vault: vault)
                        }
                        Text("只修改待重签副本的已有加载路径，不自动注入或绕过签名。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                } else if file.suffix == "deb" {
                    if let control = debControl {
                        Section("Debian 软件包信息") {
                            LabeledContent("Package", value: control.package)
                            LabeledContent("Version", value: control.version)
                            LabeledContent("Architecture", value: control.architecture)
                            if !control.description.isEmpty {
                                Text(control.description).font(.footnote).textSelection(.enabled)
                            }
                        }
                        if !control.preDepends.isEmpty {
                            Section("预依赖（\(control.preDepends.count)）") {
                                ForEach(control.preDepends) { item in
                                    Text(item.raw).font(.caption.monospaced()).textSelection(.enabled)
                                }
                            }
                        }
                        if !control.depends.isEmpty {
                            Section("依赖关系（\(control.depends.count)）") {
                                ForEach(control.depends) { item in
                                    Text(item.raw).font(.caption.monospaced()).textSelection(.enabled)
                                }
                            }
                        }
                    }
                    if debControl != nil {
                        Section("控制文件编辑") {
                            NavigationLink("修改 Depends / Pre-Depends 并重打包") {
                                DebDependencyEditorView(file: file, vault: vault)
                            }
                        }
                    }
                    Section("DEB 原始成员") {
                        ForEach(debMembers) { member in
                            LabeledContent(member.name,
                                           value: ByteCountFormatter.string(fromByteCount: member.size, countStyle: .file))
                        }
                        if let debNote { Text(debNote).font(.footnote).foregroundStyle(.orange) }
                        Text("依赖信息为只读检查，不执行越狱安装、维护脚本或插件加载。xz/zstd 控制归档已支持受限解析与依赖编辑。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
            } else {
                Section("文件状态") {
                    Label(didOpen ? "文件已变化、移除或无法核对；请返回文件库重新打开。" : "正在读取文件…", systemImage: "doc.badge.exclamationmark")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("文件检查")
        .refreshable { vault.refresh() }
        .onChange(of: phase) { value in if value == .active { vault.refresh() } }
        .task {
            vault.refresh()
            if !didOpen {
                openedFile = LocalFileDeletionApproval.openDetail(file.url, expected: expectedFile)
                didOpen = true
            }
            guard fileCurrent else { return }
            do {
                if ["ipa", "zip"].contains(file.suffix) && info == nil {
                    let inspection = try ArchiveWorkbench.inspect(file.url)
                    guard fileCurrent else { throw VaultError.unsafeSource }
                    info = inspection
                } else if file.suffix == "deb" && debMembers.isEmpty {
                    debMembers = try DebInspector.inspect(file.url)
                    do { debControl = try DebControlArchive.inspect(file.url) }
                    catch { debNote = error.localizedDescription }
                    guard fileCurrent else { throw VaultError.unsafeSource }
                }
            } catch { self.error = error.localizedDescription }
        }
        .alert("操作停止", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("关闭", role: .cancel) { error = nil }
        } message: { Text(error ?? "") }
    }

    private func stageCopy() {
        guard fileCurrent else { error = VaultError.unsafeSource.localizedDescription; return }
        let out = vault.directory.appendingPathComponent(file.url.deletingPathExtension().lastPathComponent + "-unsigned.ipa")
        staging = true
        defer { staging = false }
        do { try ArchiveWorkbench.stageDisplayName(file.url, title: editName, destination: out); vault.refresh() }
        catch { self.error = error.localizedDescription }
    }
}

/// Manual receipt navigation from a library file, without requesting a new
/// signature or installing until the existing explicit approval path is used.
@MainActor private struct LocalArtifactPublicationSection: View {
    let file: VaultFile
    @ObservedObject var vault: DocumentVault
    let expectedFile: LocalFileDeletionApproval
    @State private var publication: LocalArtifactPublication?
    @State private var snapshot: LocalFileDeletionApproval?

    var body: some View {
        Section("本机签名与安装记录") {
            if snapshot?.unchanged != true {
                Text("文件已变化或记录尚未读取，请刷新关联。").font(.caption).foregroundStyle(.orange)
            } else if let publication {
                switch publication {
                case .untracked:
                    Text("没有关联的手工签名回执；个人签名或其它产物请在安装工作台审核。").font(.caption).foregroundStyle(.secondary)
                case .conflict:
                    Text("存在冲突的历史或待入库记录；请先核对，未提供历史安装入口。").font(.caption).foregroundStyle(.orange)
                case .pending(let id):
                    NavigationLink { LocalSigningHistoryView(vault: vault, recordID: id) } label: {
                        SignerActionLabel(title: "恢复此签名产物入库", systemImage: "tray.and.arrow.down")
                    }
                case .historical(let id):
                    historyLink(id)
                    Text("历史回执缺少完整摘要或状态，不能作为已核对的签名产物安装。").font(.caption).foregroundStyle(.secondary)
                case .published(let id, let digest):
                    historyLink(id)
                    NavigationLink { LocalInstallView(vault: vault, initialArtifacts: [file.name: digest]) } label: {
                        SignerActionLabel(title: "安装此签名产物", systemImage: "iphone.and.arrow.forward")
                    }
                    Text("按历史摘要预选；安装时重新核对文件及设备授权，不自动安装。").font(.caption).foregroundStyle(.secondary)
                }
            } else {
                Text("签名历史或待入库记录不可读取，原文件保留。").font(.caption).foregroundStyle(.orange)
            }
            Button(signerTitle: "刷新签名记录关联") { reload() }
        }.onAppear { reload() }
    }
    private func historyLink(_ id: UUID) -> some View {
        NavigationLink { LocalSigningHistoryView(vault: vault, recordID: id) } label: {
            SignerActionLabel(title: "查看此签名历史", systemImage: "signature")
        }
    }
    private func reload() {
        publication = nil; snapshot = nil
        vault.refresh()
        guard vault.files.contains(where: { $0.url == file.url }),
              vault.classification(file) == "local-experimental-signed",
              let captured = LocalFileDeletionApproval.openDetail(file.url, expected: expectedFile) else { return }
        snapshot = captured
        guard let history = try? vault.signHistory().load(), let pending = try? vault.manualPublications().pending(),
              captured.unchanged else { return }
        publication = .classify(outputName: file.name, history: history, pending: pending)
    }
}
