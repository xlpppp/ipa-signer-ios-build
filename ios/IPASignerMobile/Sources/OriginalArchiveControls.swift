import SwiftUI

struct OriginalFileState: Decodable, Equatable {
    let id: String
    let state: String
    let original_name: String?
    let size_bytes: Int64?
    static func label(_ state: String) -> String {
        switch state {
        case "AVAILABLE": return "可用"
        case "ARCHIVED": return "已归档"
        case "MISSING": return "源文件缺失"
        case "CONFLICT": return "状态冲突，需管理员检查"
        default: return "未查询"
        }
    }
}

struct OriginalArchiveControls: View {
    let itemID: String
    @ObservedObject var client: MobileAPIClient
    let sourceEpoch: UUID
    let parentBusy: Bool
    let onMetadata: (OriginalFileState?) -> Void
    @State private var metadata: OriginalFileState?
    @State private var approved: OriginalFileState?
    @State private var busy = false
    @State private var confirmation = false
    @State private var renaming = false
    @State private var name = ""
    @State private var message: String?
    private var current: Bool { sourceEpoch == client.signingSessionEpoch && client.catalog != nil }
    private var state: String { metadata?.state ?? "UNKNOWN" }
    private var blocked: Bool { busy || parentBusy || !current }
    var body: some View {
        Section("原始文件管理") {
            LabeledContent("服务器状态", value: OriginalFileState.label(state))
            if let filename = metadata?.original_name { LabeledContent("文件名", value: filename) }
            if let size = metadata?.size_bytes { LabeledContent("大小", value: ByteCountFormatter.string(fromByteCount: size, countStyle: .file)) }
            Button(signerTitle: "刷新文件状态") { Task { await update() } }.disabled(blocked)
            if state == "AVAILABLE" || state == "ARCHIVED" {
                if let filename = metadata?.original_name {
                    Button { name = filename; approved = metadata; renaming = true } label: { SignerActionLabel(title: "重命名 IPA", systemImage: "pencil") }.disabled(blocked)
                }
                Button(signerTitle: state == "AVAILABLE" ? "归档原始 IPA" : "恢复原始 IPA") { approved = metadata; confirmation = true }.disabled(blocked)
            }
            Text("重命名只修改文件名记录，不修改 IPA 内部名称、Bundle ID 或签名。归档保留源文件和签名历史，可恢复。") .font(.caption).foregroundStyle(.secondary)
            if let message { Text(message).font(.caption).foregroundStyle(.secondary) }
        }
        .task { await update() }
        .onChange(of: client.signingSessionEpoch) { _ in
            metadata = nil; approved = nil; confirmation = false; renaming = false; message = nil
        }
        .alert("重命名 IPA", isPresented: $renaming) {
            TextField("文件名", text: $name)
            Button("保存") { let requested = name, snapshot = approved; approved = nil; Task { await update(rename: requested, approval: snapshot) } }
            Button("取消", role: .cancel) { approved = nil }
        } message: { Text("仅修改服务器文件名记录，保留原文件内容。") }
        .confirmationDialog(state == "AVAILABLE" ? "确认归档原始 IPA？" : "确认恢复原始 IPA？", isPresented: $confirmation) {
            Button("确认") {
                let snapshot = approved; approved = nil
                if let snapshot, let action = ServerOriginalActions.archiveAction(state: snapshot.state) {
                    Task { await update(archive: action, approval: snapshot) }
                }
            }
            Button("取消", role: .cancel) { approved = nil }
        }
    }
    @MainActor private func update(archive: Bool? = nil, rename: String? = nil, approval: OriginalFileState? = nil) async {
        guard !blocked else { return }
        let mutating = archive != nil || rename != nil
        if mutating {
            guard let approval, metadata == approval,
                  ServerOriginalActions.archiveAction(state: approval.state) != nil,
                  archive == nil || archive == ServerOriginalActions.archiveAction(state: approval.state) else {
                message = "文件状态已变化，请刷新后重新确认。"; return
            }
        }
        busy = true; metadata = nil; onMetadata(nil)
        defer { busy = false }
        do {
            let result = try await client.originalMetadata(id: itemID, archive: archive, rename: rename, expectedEpoch: sourceEpoch)
            guard current, !Task.isCancelled else { return }
            metadata = result; onMetadata(result)
            if let archive {
                message = result.state == (archive ? "ARCHIVED" : "AVAILABLE") ? (archive ? "已归档。" : "已恢复，正在重新读取签名配置。") : "返回状态与请求不同，请刷新核对。"
            } else { message = rename == nil ? nil : "文件名已更新。" }
        } catch { if current { message = mutating ? "操作结果未确认；请刷新文件状态，不要重复提交。" : error.localizedDescription } }
    }
}
