import SwiftUI

struct IPADependencyEditorView: View {
    let file: VaultFile
    @ObservedObject var vault: DocumentVault
    @State private var binaries: [String] = []
    @State private var binary = ""
    @State private var dependencies: [MachODependency] = []
    @State private var linkage: [LinkageFinding] = []
    @State private var original = ""
    @State private var replacement = ""
    @State private var message: String?
    @State private var busy = false
    @State private var loadKinds: [String: MachOLoadKind] = [:]

    private var paths: [String] {
        Array(Set(dependencies.filter { $0.command != "ID" }.map(\.path))).sorted()
    }

    private var loadablePaths: [String] {
        Array(Set(dependencies.filter { $0.command == "LOAD" || $0.command == "WEAK" }.map(\.path))).sorted()
    }

    var body: some View {
        List {
            Section("IPA 内嵌 dylib") {
                Picker("动态库", selection: $binary) {
                    Text("请选择").tag("")
                    ForEach(binaries, id: \.self) { Text($0).font(.caption).tag($0) }
                }
                if !binary.isEmpty {
                    Button(signerTitle: "扫描加载命令及包内依赖") { inspectSelected() }
                }
            }
            if !dependencies.isEmpty {
                Section("加载命令") {
                    ForEach(dependencies) { row in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(row.path).font(.caption.monospaced()).textSelection(.enabled)
                            Text("架构 \(row.slice + 1) · \(row.command)")
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                }
                Section("静态依赖诊断") {
                    ForEach(linkage) { row in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(row.state.rawValue).font(.caption.bold())
                                    .foregroundStyle(row.state == .missing || row.state == .unsafe ? Color.orange : Color.secondary)
                                Text("架构 \(row.slice + 1) · \(row.command)").font(.caption2)
                            }
                            Text(row.dependency).font(.caption.monospaced()).textSelection(.enabled)
                            if let candidate = row.candidate {
                                Text(candidate).font(.caption2.monospaced()).foregroundStyle(.secondary)
                            }
                        }
                    }
                    Text("仅检查直接加载路径；@rpath 和扩展加载位置需运行时验证。包内存在也不代表动态库签名有效。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("批量插件加载方式（已有依赖）") {
                    ForEach(loadablePaths, id: \.self) { path in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(path).font(.caption.monospaced())
                            Picker("加载方式", selection: Binding(
                                get: { loadKinds[path] ?? .preserve },
                                set: { loadKinds[path] = $0 })) {
                                ForEach(MachOLoadKind.allCases) { kind in
                                    Text(kind.rawValue).tag(kind)
                                }
                            }.pickerStyle(.segmented)
                        }
                    }
                    Button(signerTitle: "生成批量强弱依赖 unsigned IPA") { stageStrengths() }
                        .disabled(busy || !loadKinds.values.contains(where: { $0 != .preserve }))
                    Text("只调整现有 LC_LOAD_DYLIB/LC_LOAD_WEAK_DYLIB。不能新增插件、动态启停或修复被苹果拒绝的授权。")
                        .font(.caption2).foregroundStyle(.orange)
                }
                Section("新建待重签 IPA") {
                    Picker("原依赖", selection: $original) {
                        Text("请选择").tag("")
                        ForEach(paths, id: \.self) { Text($0).tag($0) }
                    }
                    TextField("替换后加载路径", text: $replacement)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    Button(signerTitle: "保存 unsigned IPA 副本") { stage() }
                        .disabled(original.isEmpty || replacement.isEmpty || busy)
                }
            }
            Section {
                Text("仅替换已存在的依赖加载路径，要求各架构一致且新路径长度适配。原 IPA 保留，输出文件签名失效，须经服务器合法重签；不修改 Entitlements。")
                    .font(.footnote).foregroundStyle(.orange)
                if let message { Text(message).font(.caption).foregroundStyle(.secondary) }
            }
        }
        .navigationTitle("IPA 依赖编辑")
        .task { loadList() }
        .onChange(of: binary) { _ in dependencies = []; linkage = []; original = ""; replacement = ""; loadKinds = [:] }
    }

    @MainActor private func loadList() {
        do { binaries = try ArchiveWorkbench.embeddedLibraries(file.url) }
        catch { message = error.localizedDescription }
    }

    @MainActor private func inspectSelected() {
        do {
            dependencies = try ArchiveWorkbench.readEmbeddedDependencies(file.url, binaryPath: binary)
            linkage = try ArchiveWorkbench.auditEmbeddedDependencies(file.url, binaryPath: binary)
        }
        catch { message = error.localizedDescription }
    }

    @MainActor private func stageStrengths() {
        guard !busy, !binary.isEmpty else { return }
        busy = true
        defer { busy = false }
        do {
            let selected = loadKinds.filter { $0.value != .preserve }
            let edits = selected.keys.sorted().map { key in
                MachOLoadEdit(oldPath: key, newPath: key, kind: selected[key] ?? .preserve)
            }
            let dest = vault.directory.appendingPathComponent(
                file.url.deletingPathExtension().lastPathComponent + "-load-unsigned.ipa")
            try ArchiveWorkbench.stageEmbeddedLoadEdits(file.url, binaryPath: binary,
                                                        edits: edits, destination: dest)
            vault.refresh()
            message = "批量编辑完成，输出未签名副本：" + dest.lastPathComponent
        } catch { message = error.localizedDescription }
    }

    @MainActor private func stage() {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let dest = vault.directory.appendingPathComponent(file.url.deletingPathExtension().lastPathComponent + "-deps-unsigned.ipa")
            try ArchiveWorkbench.stageEmbeddedDependency(file.url, binaryPath: binary,
                                                         old: original, new: replacement, destination: dest)
            vault.refresh()
            message = "未签名副本已保存：\(dest.lastPathComponent)"
        } catch { message = error.localizedDescription }
    }
}
