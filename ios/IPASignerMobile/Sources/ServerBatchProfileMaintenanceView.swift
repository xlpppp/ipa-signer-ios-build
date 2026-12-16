import SwiftUI
import UniformTypeIdentifiers

/// Separate per-configuration atomic replacements, using the existing Apple
/// CMS / P12 and active-job checks. Never imply a global rollback or success.
struct ServerBatchProfileMaintenanceView: View {
    let profiles: [ServerProfileSummary]
    @ObservedObject var client: MobileAPIClient
    let sourceEpoch: UUID
    @State private var draft = BatchProfileDraft()
    @State private var busy = false
    @State private var started = false
    @State private var stopped = false
    @State private var importer = false
    @State private var confirm = false
    @State private var target: Slot?
    @State private var results: [String: String] = [:]
    @State private var message: String?
    @Environment(\.scenePhase) private var phase
    private struct Slot { let profileID: String; let slot: String }
    private var current: Bool { sourceEpoch == client.signingSessionEpoch && client.catalog != nil }
    private var editable: Bool { current && !busy && !started }
    var body: some View {
        List {
            Section("批量更新描述文件") {
                Text("最多 5 个现有签名配置。每组保持当前 P12、授权范围和扩展绑定，逐组提交；失败或未确认时停止后续，已成功组不会回滚。") .font(.caption).foregroundStyle(.secondary)
                LabeledContent("待提交配置", value: "\(draft.ready.count)")
                LabeledContent("文件合计", value: ByteCountFormatter.string(fromByteCount: Int64(draft.totalBytes), countStyle: .file))
                if let message { Text(message).font(.caption).foregroundStyle(.secondary) }
            }
            Section("选择配置与描述文件") {
                ForEach(profiles) { profile in profileRow(profile) }
            }
            Section("提交与结果") {
                if busy {
                    ProgressView()
                    if started { Button(signerTitle: "停止后续更新") { stopped = true }.disabled(stopped) }
                }
                if !started {
                    Button { confirm = true } label: { SignerActionLabel(title: "审核并更新 \(draft.ready.count) 个配置", icon: "ActionSave") }
                        .buttonStyle(.borderedProminent).disabled(!editable || draft.ready.isEmpty || phase != .active)
                } else if !busy {
                    Text("请返回同步页刷新并核对每个配置；未确认的操作不得自动重试。") .font(.caption)
                }
                if !current { Text("会话已切换，后续提交已停止。") .foregroundStyle(.secondary) }
            }
        }.navigationTitle("批量更新描述文件")
        .onChange(of: client.signingSessionEpoch) { _ in stopped = true; draft.clear(); target = nil; importer = false; confirm = false }
        .onChange(of: phase) { value in if value != .active && started { stopped = true } }
        .onDisappear { stopped = true; target = nil; draft.clear() }
        .fileImporter(isPresented: $importer, allowedContentTypes: [.item]) { result in
            guard editable, let selected = target else { return }
            target = nil
            do {
                let url = try result.get()
                let access = url.startAccessingSecurityScopedResource(); defer { if access { url.stopAccessingSecurityScopedResource() } }
                let info = try url.resourceValues(forKeys: [.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey])
                guard url.pathExtension.lowercased() == "mobileprovision", info.isRegularFile == true, info.isSymbolicLink == false,
                      let size = info.fileSize, (1...2_097_152).contains(size) else { throw BatchProfileDraft.Failure.invalid }
                let data = try Data(contentsOf: url)
                guard data.count == size else { throw BatchProfileDraft.Failure.invalid }
                try draft.stage(profileID: selected.profileID, slot: selected.slot, data: data, name: url.lastPathComponent)
                message = nil
            } catch { message = error.localizedDescription }
        }
        .confirmationDialog("提交已审核的配置？", isPresented: $confirm, titleVisibility: .visible) {
            Button("确认逐组更新") { Task { await run() } }
            Button("取消", role: .cancel) { }
        }
    }
    @ViewBuilder private func profileRow(_ profile: ServerProfileSummary) -> some View {
        DisclosureGroup {
            if let entry = draft.entries.first(where: { $0.profileID == profile.id }) {
                slotRow(profile.id, slot: "main", label: profile.bundle_pattern, name: entry.names["main"])
                ForEach(profile.extensions) { ext in slotRow(profile.id, slot: ext.id, label: ext.bundle_pattern, name: entry.names[ext.id]) }
                if !started { Button(signerTitle: "取消本组审核") { draft.remove(profileID: profile.id) }.disabled(!editable) }
            } else if !started {
                Button(signerTitle: "读取配置并准备更新") { Task { await review(profile) } }.disabled(!editable || draft.entries.count >= BatchProfileDraft.maxConfigurations)
            }
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(profile.name).font(.headline)
                Text(profile.bundle_pattern).font(.caption).foregroundStyle(.secondary)
                if let result = results[profile.id] { Text(result).font(.caption) }
                else if let entry = draft.entries.first(where: { $0.profileID == profile.id }) {
                    Text(started && !busy ? "未执行" : "已选 \(entry.uploads.count) 份文件").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
    private func slotRow(_ profileID: String, slot: String, label: String, name: String?) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text(label).font(.caption).textSelection(.enabled)
                if let name { Text(name).font(.caption2).foregroundStyle(.secondary).lineLimit(2) }
                if !started {
                    Button(signerTitle: name == nil ? "选择描述文件" : "重新选择") { target = Slot(profileID: profileID, slot: slot); importer = true }.buttonStyle(.borderless).disabled(!editable)
                }
            }
            Spacer(minLength: 0)
            if name != nil && !started { Button(role: .destructive) { draft.unstage(profileID: profileID, slot: slot) } label: { SignerGlyph(icon: SignerActionIcon.forSymbol("minus.circle")).accessibilityLabel("取消文件") }.buttonStyle(.borderless).disabled(!editable) }
        }
    }
    @MainActor private func review(_ profile: ServerProfileSummary) async {
        guard editable else { return }; busy = true; defer { busy = false }
        do {
            let state = try await client.profileMaintenanceState(profileID: profile.id, expectedEpoch: sourceEpoch)
            guard current else { return }
            try draft.review(profileID: profile.id, revision: state.revision, extensionIDs: profile.extensions.map(\.id))
            message = nil
        } catch { if current { message = error.localizedDescription } }
    }
    @MainActor private func run() async {
        guard editable, phase == .active, !draft.ready.isEmpty else { return }
        let plan = draft.ready
        started = true; busy = true; stopped = false; defer { busy = false; draft.clear() }
        for item in plan {
            guard current, !stopped, !Task.isCancelled, phase == .active else { break }
            do {
                let receipt = try await client.replaceServerProfiles(profileID: item.profileID, revision: item.revision, uploads: item.uploads, expectedEpoch: sourceEpoch)
                results[item.profileID] = "已确认更新 \(receipt.updated.count) 份"
            } catch {
                results[item.profileID] = "未确认更新，需重新审核"; stopped = true
            }
        }
        for item in plan where results[item.profileID] == nil { results[item.profileID] = "未执行" }
    }
}
