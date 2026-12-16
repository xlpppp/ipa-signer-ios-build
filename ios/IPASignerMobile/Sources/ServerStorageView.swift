import SwiftUI

struct ServerStorageCategory: Decodable, Identifiable {
    let kind: String; let files: Int; let bytes: Int64; let archived: Int; let missing: Int; let conflicts: Int
    var id: String { kind }
}
struct ServerDuplicateGroup: Decodable, Identifiable {
    let kind: String; let sha256: String; let size_bytes: Int64; let count: Int; let items: [ServerLibraryItem]
    var id: String { kind + ":" + sha256 + ":" + String(size_bytes) }
}
struct ServerCrossTypeItem: Decodable, Identifiable {
    let kind: String; let id: String; let title: String; let bundle_id: String; let version: String; let file_state: String?
    var selfKey: String { kind + ":" + id }
    var libraryItem: ServerLibraryItem { ServerLibraryItem(id: id, title: title, bundle_id: bundle_id, version: version, file_state: file_state) }
}
struct ServerCrossTypeGroup: Decodable, Identifiable {
    let sha256: String; let size_bytes: Int64; let count: Int; let items: [ServerCrossTypeItem]
    var id: String { sha256 + ":" + String(size_bytes) }
}
struct ServerStorageSummary: Decodable {
    let schema: Int; let categories: [ServerStorageCategory]; let disk_total_bytes: Int64; let disk_free_bytes: Int64
    let duplicate_group_count: Int; let duplicates: [ServerDuplicateGroup]; let truncated: Bool; let duplicate_evidence: String
    let cross_type_group_count: Int?; let cross_type_duplicates: [ServerCrossTypeGroup]?
}
struct ServerBatchDeleteSelection: Identifiable {
    let id = UUID(); let items: [ServerLibraryItem]; let kind: ServerArtifactKind; let epoch: UUID
}

struct ServerStorageView: View {
    @ObservedObject var client: MobileAPIClient
    @ObservedObject var vault: DocumentVault
    let sourceEpoch: UUID
    @State private var summary: ServerStorageSummary?
    @State private var message: String?
    @State private var busy = false
    private var current: Bool { sourceEpoch == client.signingSessionEpoch && client.catalog != nil }
    private func bytes(_ count: Int64) -> String { ByteCountFormatter.string(fromByteCount: count, countStyle: .file) }
    var body: some View {
        List {
            if let data = summary, current {
                Section("磁盘容量") {
                    LabeledContent("总容量", value: bytes(data.disk_total_bytes))
                    LabeledContent("可用容量", value: bytes(data.disk_free_bytes))
                    if data.disk_total_bytes > 0 { ProgressView(value: min(1, max(0, 1 - Double(data.disk_free_bytes) / Double(data.disk_total_bytes)))) }
                }
                Section("IPA 文件库") {
                    ForEach(data.categories) { category in
                        VStack(alignment: .leading, spacing: 6) {
                            LabeledContent(ServerArtifactKind(rawValue: category.kind)?.label ?? category.kind, value: bytes(category.bytes))
                            Text("\(category.files) 个文件 · \(category.archived) 已归档 · \(category.missing) 缺失 · \(category.conflicts) 异常").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Text("按现存文件逻辑大小统计，不代表硬链接或文件系统实际占用。") .font(.caption).foregroundStyle(.secondary)
                }
                if client.apiContract?.supports("retention_preview_v1") == true {
                    Section("存储保留建议") {
                        NavigationLink { ServerRetentionView(client:client,vault:vault,sourceEpoch:sourceEpoch) } label: { SignerSettingsRow(title:"旧归档回收预览",symbol:"archivebox",subtitle:"只读建议 · 手工审核") }
                    }
                }
                crossTypeSection(data)
                Section("重复候选 · \(data.duplicate_group_count) 组") {
                    Text("按记录的 SHA-256 和当前大小分组，未重新读取文件内容。请保留至少一份；删除前仍由服务器检查文件哈希及任务关联。") .font(.caption).foregroundStyle(.secondary)
                    ForEach(data.duplicates) { group in
                        if let kind = ServerArtifactKind(rawValue: group.kind) {
                            DisclosureGroup("\(kind.label) · \(group.count) 份 · \(bytes(group.size_bytes)) / 份") {
                                ForEach(group.items) { item in
                                    NavigationLink { ServerArtifactDetail(item: item, kind: kind, client: client, vault: vault, sourceEpoch: sourceEpoch) } label: {
                                        VStack(alignment: .leading) { Text(item.title + " · v" + item.version); Text(String(item.id.prefix(12)) + " · " + (item.file_state ?? "")).font(.caption).foregroundStyle(.secondary) }
                                    }
                                }
                                if group.count > group.items.count { Text("仅显示前 20 份，请在文件库继续审核。") .font(.caption) }
                            }
                        }
                    }
                    if data.truncated { Text("数据较多，仅显示有限范围；本次统计可能不完整。") .font(.caption).foregroundStyle(.orange) }
                }
            }
            if busy { ProgressView("正在统计文件…") }
            if let message { Text(message).font(.caption).foregroundStyle(.secondary) }
            Button { Task { await load() } } label: { SignerActionLabel(title: "刷新统计", icon: "ActionRefresh") }.disabled(!current || busy)
        }.navigationTitle("存储管理").task { await load() }.refreshable { await load() }
         .onChange(of: client.libraryRevision) { _ in Task { await load() } }
         .onChange(of: client.signingSessionEpoch) { _ in summary = nil; message = nil }
    }
    @ViewBuilder private func crossTypeSection(_ data: ServerStorageSummary) -> some View {
        if let groups = data.cross_type_duplicates, let count = data.cross_type_group_count {
            Section("跨类型重复候选 · \(count) 组") {
                Text("原始与外部 IPA 记录哈希和大小相同；签名产物没有持久化 SHA-256，暂不计入。不会自动删除。") .font(.caption).foregroundStyle(.secondary)
                ForEach(groups) { group in
                    DisclosureGroup("\(group.count) 份 · \(bytes(group.size_bytes)) / 份") {
                        ForEach(group.items, id: \.selfKey) { entry in
                            if let kind = ServerArtifactKind(rawValue: entry.kind) {
                                NavigationLink { ServerArtifactDetail(item: entry.libraryItem, kind: kind, client: client, vault: vault, sourceEpoch: sourceEpoch) } label: {
                                    VStack(alignment: .leading) { Text(entry.title + " · v" + entry.version); Text(kind.label + " · " + String(entry.id.prefix(12))).font(.caption).foregroundStyle(.secondary) }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    @MainActor private func load() async {
        guard current, !busy else { return }; busy = true; defer { busy = false }
        do { let data = try await client.storageSummary(expectedEpoch: sourceEpoch); guard current else { return }; summary = data; message = nil }
        catch { if current { message = error.localizedDescription } }
    }
}

/// Stop only before the next request. An unobserved result is not automatically replayed.
struct ServerBatchDeleteView: View {
    let selection: ServerBatchDeleteSelection
    @ObservedObject var client: MobileAPIClient
    @Environment(\.dismiss) private var dismiss
    @State private var busy = false
    @State private var stopped = false
    @State private var started = false
    @State private var confirm = false
    @State private var results: [String:String] = [:]
    private var current: Bool { selection.epoch == client.signingSessionEpoch && client.catalog != nil }
    var body: some View {
        NavigationStack {
            List {
                Section("删除 \(selection.kind.label) · \(selection.items.count) 项") {
                    Text("永久删除所选文件，不自动清理其他文件或签名历史。签名 IPA 的安装链接同时撤销；活动任务关联的文件会被拒绝。") .font(.caption).foregroundStyle(.secondary)
                    ForEach(selection.items) { item in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(item.title + " · v" + item.version).font(.headline)
                            Text(item.bundle_id + " · " + String(item.id.prefix(12))).font(.caption).foregroundStyle(.secondary)
                            Text(results[item.id] ?? (started && !busy ? "未执行" : "待处理")).font(.caption)
                        }
                    }
                }
                if !current { Text("会话已切换，停止后续操作。") }
                if busy {
                    ProgressView(value: Double(results.count), total: Double(max(1, selection.items.count)))
                    Button { stopped = true } label: { SignerActionLabel(title: "停止后续删除", icon: "ActionClose") }.disabled(stopped)
                } else if !started && current {
                    Button(role: .destructive) { confirm = true } label: { SignerActionLabel(title: "确认删除所选文件", icon: "ActionDelete") }
                } else { Text("请刷新文件库核对结果；不自动重试未确认的删除。") .font(.caption) }
            }.navigationTitle("批量删除").toolbar { ToolbarItem(placement: .cancellationAction) { Button(signerTitle: "关闭") { dismiss() }.disabled(busy) } }
            .interactiveDismissDisabled(busy)
            .confirmationDialog("永久删除选中的文件？", isPresented: $confirm, titleVisibility: .visible) {
                Button("永久删除", role: .destructive) { Task { await run() } }
            }
        }
    }
    @MainActor private func run() async {
        guard current, !started, ServerBatchSigningPolicy.validSelection(selection.items.map(\.id)) else { return }
        started = true; busy = true; defer { busy = false }
        for item in selection.items {
            guard current, !stopped, !Task.isCancelled else { break }
            do { try await client.deleteServerArtifact(kind: selection.kind, id: item.id, expectedEpoch: selection.epoch); results[item.id] = "删除成功" }
            catch { results[item.id] = "未确认删除：" + error.localizedDescription; stopped = true }
        }
    }
}
