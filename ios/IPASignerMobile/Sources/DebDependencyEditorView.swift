import SwiftUI

/// Edits only Debian Depends/Pre-Depends fields in a local staging copy.
/// This screen cannot install jailbreak packages or run maintainer scripts.
struct DebDependencyEditorView: View {
    let file: VaultFile
    @ObservedObject var vault: DocumentVault
    @State private var info: DebControlInfo?
    @State private var depends = ""
    @State private var preDepends = ""
    @State private var error: String?
    @State private var saved: String?
    @State private var busy = false

    var body: some View {
        Form {
            Section("软件包") {
                if let info {
                    LabeledContent("Package", value: info.package)
                    LabeledContent("Version", value: info.version)
                    LabeledContent("Architecture", value: info.architecture)
                }
            }
            Section("Depends（用英文逗号分隔）") {
                TextEditor(text: $depends).frame(minHeight: 90)
                    .font(.system(.footnote, design: .monospaced))
            }
            Section("Pre-Depends（可留空）") {
                TextEditor(text: $preDepends).frame(minHeight: 70)
                    .font(.system(.footnote, design: .monospaced))
            }
            Section("输出") {
                Button(signerTitle: "生成新的 DEB 副本") { save() }
                    .disabled(busy || info == nil)
                Text("支持 control.tar、control.tar.gz、control.tar.xz、control.tar.zst；只替换依赖字段并重打包控制归档。data.tar 和维护脚本内容保持不变，不覆盖原 DEB、不运行安装。修改依赖可能导致包在目标环境无法使用。")
                    .font(.footnote).foregroundStyle(.orange)
                if let saved { Text(saved).font(.caption).foregroundStyle(.secondary) }
                if let error { Text(error).font(.caption).foregroundStyle(.orange) }
            }
        }
        .navigationTitle("DEB 依赖编辑")
        .task {
            guard info == nil else { return }
            do {
                let meta = try DebControlArchive.inspect(file.url)
                info = meta
                depends = meta.depends.map(\.raw).joined(separator: ", ")
                preDepends = meta.preDepends.map(\.raw).joined(separator: ", ")
            } catch { self.error = error.localizedDescription }
        }
    }

    @MainActor private func save() {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        let destination = vault.directory.appendingPathComponent(
            file.url.deletingPathExtension().lastPathComponent + "-deps-edited.deb")
        do {
            try DebControlArchive.stageDependencies(file.url, destination: destination,
                depends: depends.trimmingCharacters(in: .whitespacesAndNewlines),
                preDepends: preDepends.trimmingCharacters(in: .whitespacesAndNewlines))
            vault.refresh()
            saved = "已保存：" + destination.lastPathComponent
            error = nil
        } catch { self.error = error.localizedDescription }
    }
}
