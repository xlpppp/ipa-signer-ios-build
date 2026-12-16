import SwiftUI

/// Local-only editor. No unsigned binary is ever advertised as installable.
struct MachODependencyEditorView: View {
    let file: VaultFile
    @ObservedObject var vault: DocumentVault
    @State private var dependencies: [MachODependency] = []
    @State private var selectedPath = ""
    @State private var replacement = ""
    @State private var error: String?
    @State private var info: String?
    @State private var working = false
    @State private var loadKinds: [String: MachOLoadKind] = [:]

    private var paths: [String] {
        Array(Set(dependencies.filter { $0.command != "ID" }.map(\.path))).sorted()
    }

    private var loadablePaths: [String] {
        Array(Set(dependencies.filter { $0.command == "LOAD" || $0.command == "WEAK" }.map(\.path))).sorted()
    }

    var body: some View {
        List {
            Section("依赖加载命令") {
                if let error { Text(error).font(.footnote).foregroundStyle(.orange) }
                ForEach(dependencies) { item in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.path).font(.caption.monospaced()).textSelection(.enabled)
                        Text("架构 \(item.slice + 1) · \(item.command)")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
                if dependencies.isEmpty { Text("未检测到可读取的依赖加载命令") }
            }
            Section("批量强弱依赖（已有加载命令）") {
                ForEach(loadablePaths, id: \.self) { path in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(path).font(.caption.monospaced())
                        Picker("加载方式", selection: Binding(
                            get: { loadKinds[path] ?? .preserve },
                            set: { loadKinds[path] = $0 })) {
                            ForEach(MachOLoadKind.allCases) { kind in Text(kind.rawValue).tag(kind) }
                        }.pickerStyle(.segmented)
                    }
                }
                Button(signerTitle: "生成批量强弱依赖副本") { stageStrengths() }
                    .disabled(working || !loadKinds.values.contains(where: { $0 != .preserve }))
                Text("可调整已有依赖的弱/强加载语义，不会向 dylib 注入新的 LC_LOAD_DYLIB。输出必须合法重签。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section("生成待重签依赖编辑副本") {
                Picker("原依赖路径", selection: $selectedPath) {
                    Text("请选择").tag("")
                    ForEach(paths, id: \.self) { Text($0).tag($0) }
                }
                TextField("新依赖路径（必须适配原命令空间）", text: $replacement)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                Button(signerTitle: "生成 unsigned dylib") { stage() }
                    .disabled(selectedPath.isEmpty || replacement.isEmpty || working)
                Text("仅修改明确选中的 Mach-O 加载命令路径；要求所有架构一致、剩余长度可容纳。原文件不变，输出需要使用合法证书重新签名。")
                    .font(.footnote).foregroundStyle(.orange)
                if let info { Text(info).font(.caption).foregroundStyle(.secondary) }
            }
        }
        .navigationTitle("Mach-O 依赖")
        .task { read() }
    }

    @MainActor private func read() {
        do {
            guard file.size > 0, file.size <= Int64(MachODependencies.maximumBytes) else {
                throw MachOPlanError.fileTooLarge
            }
            let bytes = try Data(contentsOf: file.url, options: .mappedIfSafe)
            dependencies = try MachODependencies.inspect(bytes)
        } catch { self.error = error.localizedDescription }
    }

    @MainActor private func stageStrengths() {
        guard !working else { return }
        working = true
        defer { working = false }
        do {
            let selected = loadKinds.filter { $0.value != .preserve }
            let edits = selected.keys.sorted().map { key in
                MachOLoadEdit(oldPath: key, newPath: key, kind: selected[key] ?? .preserve)
            }
            let dest = vault.directory.appendingPathComponent(
                file.url.deletingPathExtension().lastPathComponent + "-load-unsigned.dylib")
            guard !FileManager.default.fileExists(atPath: dest.path) else { throw VaultError.duplicate }
            let source = try Data(contentsOf: file.url, options: .mappedIfSafe)
            let updated = try MachODependencies.stageLoadEdits(source, edits: edits)
            try updated.write(to: dest, options: .atomic)
            vault.refresh()
            info = "批量加载方式副本已保存：" + dest.lastPathComponent
        } catch { self.error = error.localizedDescription }
    }

    @MainActor private func stage() {
        guard !working else { return }
        working = true
        defer { working = false }
        do {
            let dest = vault.directory.appendingPathComponent(
                file.url.deletingPathExtension().lastPathComponent + "-unsigned.dylib")
            guard !FileManager.default.fileExists(atPath: dest.path) else { throw VaultError.duplicate }
            let original = try Data(contentsOf: file.url, options: .mappedIfSafe)
            let modified = try MachODependencies.stageReplacement(original,
                                                                 old: selectedPath, new: replacement)
            try modified.write(to: dest, options: .atomic)
            vault.refresh()
            info = "待重签副本已保存：\(dest.lastPathComponent)"
        } catch { self.error = error.localizedDescription }
    }
}
