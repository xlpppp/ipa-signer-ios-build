import SwiftUI
import UniformTypeIdentifiers

/// Plugin choices affect only a newly staged IPA. No installed-app hot switch.
struct IPAPluginInjectionView: View {
    let file: VaultFile
    @ObservedObject var vault: DocumentVault
    @State private var selected = Set<String>()
    @State private var weak = Set<String>()
    @State private var noNewPlugins = false
    @State private var result: String?
    @State private var error: String?
    @State private var busy = false
    @State private var showingCrashImporter = false
    @State private var findings: [PluginCrashFinding] = []
    @State private var diagnosticError: String?

    private var libraries: [VaultFile] {
        vault.files.filter { $0.suffix == "dylib" && $0.url != file.url }
    }

    var body: some View {
        Form {
            Section("插件构建策略") {
                Toggle("不注入新插件（原文件副本）", isOn: $noNewPlugins)
                Text("此开关仅影响本次输出，不会即时停止已安装 App 中的插件；原 IPA 里已有的插件也不会被移除。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section("本地插件（最多启用 20 个）") {
                if libraries.isEmpty {
                    Text("先在文件工具中导入 .dylib。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                ForEach(libraries) { library in
                    VStack(alignment: .leading, spacing: 4) {
                        Button {
                            if selected.contains(library.name) {
                                selected.remove(library.name)
                                weak.remove(library.name)
                            } else if selected.count < 20 {
                                selected.insert(library.name)
                            }
                        } label: {
                            SignerActionLabel(title: library.name, icon: selected.contains(library.name) ? "ActionCheck" : "ActionUnselected")
                        }
                        if selected.contains(library.name) {
                            Toggle("弱依赖（可选加载，不保证崩溃恢复）", isOn: Binding(
                                get: { weak.contains(library.name) },
                                set: { isWeak in
                                    if isWeak { weak.insert(library.name) }
                                    else { weak.remove(library.name) }
                                }))
                                .font(.caption)
                        }
                    }
                    .disabled(noNewPlugins)
                }
            }
            Section("生成及回退") {
                Text("仅检查并打包已启用的插件；依赖缺失、循环依赖、Mach-O 空间不足会拒绝生成。")
                    .font(.footnote)
                Button(signerTitle: noNewPlugins ? "生成原始 IPA 副本" : "生成多插件 unsigned IPA") { stage() }
                    .disabled(busy || (!noNewPlugins && selected.isEmpty))
                if busy { ProgressView("检查并重打包…") }
                if let result { Text(result).font(.footnote).foregroundStyle(.secondary) }
                if let error { Text(error).font(.footnote).foregroundStyle(.orange) }
            }
            Section("本地崩溃日志诊断") {
                Button(signerTitle: "选择 .ips / .crash / .log 文件") { showingCrashImporter = true }
                Text("日志仅在本机解析，限 512 KiB；只显示错误类别，不上传原始报告。分类是线索，不等于已确认根因。")
                    .font(.footnote).foregroundStyle(.secondary)
                if let diagnosticError { Text(diagnosticError).font(.caption).foregroundStyle(.orange) }
                ForEach(findings, id: \.code) { finding in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(finding.code).font(.caption.monospaced())
                        Text(finding.guidance).font(.footnote)
                    }
                }
            }
            Section("授权与运行限制") {
                Text("任何修改过的 IPA 均须在服务器重新签名。iOS 强制同 Team 动态库代码签名；本页无法为其他 App 的运行时添加、即时启停插件，也不自动授予 App Groups/VPN 权限。")
                    .font(.footnote).foregroundStyle(.orange)
            }
        }
        .navigationTitle("插件管理与诊断")
        .fileImporter(isPresented: $showingCrashImporter,
                      allowedContentTypes: [.item], allowsMultipleSelection: false) { response in
            do {
                guard let url = try response.get().first else { return }
                try importCrash(url)
            } catch {
                findings = []
                diagnosticError = "日志读取或解析失败（不上传）：" + String(describing: type(of: error))
            }
        }
    }

    private func importCrash(_ url: URL) throws {
        guard ["ips", "crash", "log"].contains(url.pathExtension.lowercased()) else {
            throw PluginCrashError.invalidText
        }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              let size = values.fileSize, size > 0, size <= PluginCrashDiagnostics.maximumBytes else {
            throw PluginCrashError.tooLarge
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        findings = try PluginCrashDiagnostics.examine(
            try handle.read(upToCount: PluginCrashDiagnostics.maximumBytes + 1) ?? Data())
        diagnosticError = nil
    }

    @MainActor private func stage() {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let rules = libraries.map {
                PluginBuildRule(name: $0.name, enabled: selected.contains($0.name),
                                weak: weak.contains($0.name))
            }
            let decision = try PluginBuildPolicy.resolve(
                rules, mode: noNewPlugins ? .noNewPlugins : .injectEnabled)
            let stem = file.url.deletingPathExtension().lastPathComponent
            if decision.unchangedSourceCopy {
                // This copies the input byte-for-byte. It does not remove preexisting plugins.
                let destination = vault.directory.appendingPathComponent(stem + "-source-copy.ipa")
                guard destination.standardizedFileURL != file.url.standardizedFileURL,
                      !FileManager.default.fileExists(atPath: destination.path) else { throw VaultError.duplicate }
                _ = try ArchiveWorkbench.inspect(file.url)
                try FileManager.default.copyItem(at: file.url, to: destination)
                result = "已生成原始文件副本（原有插件未移除）：" + destination.lastPathComponent
            } else {
                let files = libraries.filter { decision.enabledNames.contains($0.name) }.map(\.url)
                guard files.count == decision.enabledNames.count else { throw PluginBundleError.invalidLibrary }
                let destination = vault.directory.appendingPathComponent(stem + "-plugins-unsigned.ipa")
                try ArchiveWorkbench.stagePluginInjection(file.url, pluginFiles: files,
                                                          weakNames: decision.weakNames,
                                                          destination: destination)
                result = "待签名副本已生成（启用 \(files.count) 个新插件）：" + destination.lastPathComponent
            }
            vault.refresh()
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}
