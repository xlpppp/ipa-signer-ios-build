import SwiftUI
import UniformTypeIdentifiers

struct SigningDylibCandidate: Decodable, Identifiable {
    let name: String; let paths: [String]; let path_count: Int; let size_bytes: Int64
    var id: String { name }
}
struct SigningDylibList: Decodable {
    let app_id: String; let items: [SigningDylibCandidate]; let truncated: Bool
}
struct ServerPluginResource: Decodable, Identifiable {
    let id: String; let name: String; let size_bytes: Int64; let comment: String?
}
struct ServerPluginSelection: Decodable {
    let app_id: String; let bundle_id: String; let plugins: [ServerPluginResource]; let bound_ids: [String]; let revision: String
}

/// Library binding edits apply to all versions of this exact source Bundle ID.
struct ServerPluginSelectionView: View {
    let appID: String
    let sourceEpoch: UUID
    @ObservedObject var client: MobileAPIClient
    let onSave: ([String]) -> Void
    @State private var model: ServerPluginSelection?
    @State private var chosen = Set<String>()
    @State private var busy = false
    @State private var confirm = false
    @State private var importer = false
    @State private var picked: URL?
    @State private var message: String?
    @Environment(\.dismiss) private var dismiss
    private var current: Bool { sourceEpoch == client.signingSessionEpoch && client.catalog != nil }
    var body: some View {
        List {
            Section("应用插件绑定") {
                Text("保存会更新同一 Bundle ID 所有版本的插件绑定。专用签名预设仍不注入插件。") .font(.caption).foregroundStyle(.secondary)
                if let model { Text(model.bundle_id).font(.caption).textSelection(.enabled) }
                if let message { Text(message).font(.caption).foregroundStyle(.secondary) }
                if busy { ProgressView() }
                Button { Task { await load() } } label: { SignerActionLabel(title: "刷新插件资源库", icon: "ActionRefresh") }.disabled(busy || !current)
            }
            if client.apiContract?.supports("plugin_upload_v1") == true {
                Section("上传插件资源") {
                    Text("仅上传可信来源的 dylib 或 ZIP，单文件最多 256 MiB。上传后不会自动绑定或注入，请在下方选择。") .font(.caption).foregroundStyle(.secondary)
                    Button { importer = true } label: { SignerActionLabel(title: "选择插件文件", systemImage: "folder") }.disabled(busy || !current || model.map { Set($0.bound_ids) != chosen } != false)
                    if let picked {
                        Text(picked.lastPathComponent).font(.caption).lineLimit(2)
                        Button { Task { await upload(picked) } } label: { SignerActionLabel(title: "上传到资源库", systemImage: "square.and.arrow.up") }.disabled(busy || !current || model.map { Set($0.bound_ids) != chosen } != false)
                        Button(signerTitle: "取消选择") { self.picked = nil }.disabled(busy)
                    }
                }
            }
            if let model {
                Section("资源库 · 已选 \(chosen.count)/20") {
                    if model.plugins.isEmpty { Text("资源库为空。请先上传可信插件。") }
                    ForEach(model.plugins) { plugin in
                        Toggle(isOn: Binding(get: { chosen.contains(plugin.id) }, set: { enabled in
                            if enabled && chosen.count < 20 { chosen.insert(plugin.id) }
                            else if !enabled { chosen.remove(plugin.id) }
                        })) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(plugin.name)
                                Text(ByteCountFormatter.string(fromByteCount: plugin.size_bytes, countStyle: .file)).font(.caption).foregroundStyle(.secondary)
                                if let comment = plugin.comment, !comment.isEmpty { Text(comment).font(.caption).foregroundStyle(.secondary) }
                            }
                        }.disabled(busy || !current || (!chosen.contains(plugin.id) && chosen.count >= 20))
                    }
                    Button { confirm = true } label: { SignerActionLabel(title: "保存应用插件绑定", icon: "ActionSave") }.disabled(busy || !current || Set(model.bound_ids) == chosen)
                }
            }
        }.navigationTitle("插件管理")
        .task { await load() }
        .onChange(of: client.signingSessionEpoch) { _ in model = nil; chosen = []; confirm = false; picked = nil; importer = false }
        .fileImporter(isPresented: $importer, allowedContentTypes: [.item]) { result in
            guard current else { return }
            do {
                let url = try result.get()
                guard ["zip","dylib"].contains(url.pathExtension.lowercased()) else { throw VaultError.unsupported }
                picked = url; message = nil
            } catch { picked = nil; message = "请选择 .dylib 或 .zip 文件。" }
        }
        .confirmationDialog("替换当前应用的插件绑定？", isPresented: $confirm) {
            Button("保存绑定") { Task { await save() } }
            Button("取消", role: .cancel) { }
        }
    }
    @MainActor private func load() async {
        guard current, !busy else { return }; busy = true; defer { busy = false }
        do { let value = try await client.appPluginSelection(appID: appID, expectedEpoch: sourceEpoch); guard current else { return }; model = value; chosen = Set(value.bound_ids); message = nil }
        catch { if current { message = error.localizedDescription } }
    }
    @MainActor private func upload(_ url: URL) async {
        guard current, !busy, let model, Set(model.bound_ids) == chosen else { return }
        busy = true; defer { busy = false }
        let scoped = url.startAccessingSecurityScopedResource(); defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let receipt = try await client.uploadServerPlugin(url, appID: appID, expectedEpoch: sourceEpoch)
            guard current else { return }
            picked = nil
            let updated = try await client.appPluginSelection(appID: appID, expectedEpoch: sourceEpoch)
            guard current, updated.plugins.contains(where: { $0.id == receipt.id }) else { throw MobileAPIError.uploadNotObserved }
            self.model = updated; chosen = Set(updated.bound_ids); message = "资源已确认存在，请选择需要绑定的插件后保存。"
        } catch {
            if current { picked = nil; self.model = nil; chosen = []; message = "上传结果未确认；请刷新资源库核对，不自动重试。" }
        }
    }
    @MainActor private func save() async {
        guard current, !busy, let model else { return }; busy = true; defer { busy = false }
        do { let result = try await client.updateAppPluginSelection(appID: appID, revision: model.revision, selected: chosen.sorted(), expectedEpoch: sourceEpoch); guard current else { return }; onSave(result.bound_ids); dismiss() }
        catch { if current { message = "保存未确认；请刷新后核对绑定，不自动重试。" } }
    }
}
