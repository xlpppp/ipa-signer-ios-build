import SwiftUI

struct ServerRetentionPreview: Decodable {
    let schema: Int; let days: Int; let keep: Int; let candidates: [ServerLibraryItem]
    let candidate_count: Int; let candidate_bytes: Int64; let truncated: Bool; let policy: String
}

@MainActor struct ServerRetentionView: View {
    @ObservedObject var client: MobileAPIClient
    @ObservedObject var vault: DocumentVault
    let sourceEpoch: UUID
    @State private var days = 90
    @State private var keep = 2
    @State private var data: ServerRetentionPreview?
    @State private var busy = false
    @State private var message: String?
    private var current: Bool { sourceEpoch == client.signingSessionEpoch && client.catalog != nil }
    var body: some View {
        List {
            if current {
                Section("保留规则 · 只读预览") {
                    Picker("原始记录创建早于",selection:$days) { ForEach([30,90,180,365],id:\.self) { Text("\($0) 天").tag($0) } }.disabled(busy)
                    Picker("每个应用保留最近",selection:$keep) { ForEach(1...5,id:\.self) { Text("\($0) 条现存原始记录").tag($0) } }.disabled(busy)
                    Text("只建议回收旧归档原始 IPA，排除活动签名与续期源；签名产物、外部 IPA 不在规则内。不会自动删除任何文件。") .font(.caption).foregroundStyle(.secondary)
                    Button { Task { await refresh() } } label: { SignerActionLabel(title:"生成回收预览",icon:"ActionRefresh") }.disabled(busy)
                    if busy { ProgressView() }
                    if let message { Text(message).font(.caption) }
                }
                if let data, data.days == days, data.keep == keep {
                    Section("候选文件") {
                        Text("\(data.candidate_count) 项 · "+ByteCountFormatter.string(fromByteCount:data.candidate_bytes,countStyle:.file))
                        if data.truncated { Text("仅扫描有限范围并展示前 100 条，不代表完整清单。") .font(.caption).foregroundStyle(.secondary) }
                        ForEach(data.candidates) { item in
                            NavigationLink { ServerArtifactDetail(item:item,kind:.original,client:client,vault:vault,sourceEpoch:sourceEpoch) } label: {
                                SignerSettingsRow(title:item.title+" v"+item.version,symbol:"archivebox",subtitle:item.fileSummary)
                            }
                        }
                        Text("打开单项核对当前状态后手工删除。预览不保证文件仍满足规则。") .font(.caption).foregroundStyle(.secondary)
                    }
                }
            } else { Text("服务器会话已切换，请返回存储管理。") }
        }.navigationTitle("旧归档回收")
        .onChange(of:days) { _ in data=nil }.onChange(of:keep) { _ in data=nil }
        .onChange(of:client.signingSessionEpoch) { _ in data=nil; message=nil }
        .onChange(of:client.libraryRevision) { _ in data=nil }
    }
    private func refresh() async {
        guard current,!busy else { return }; busy=true; defer { busy=false }
        let requestedDays=days, requestedKeep=keep, revision=client.libraryRevision
        do { let value=try await client.retentionPreview(days:requestedDays,keep:requestedKeep,expectedEpoch:sourceEpoch)
            guard current,days==requestedDays,keep==requestedKeep,revision==client.libraryRevision else { return }; data=value;message=nil
        } catch { if current { data=nil;message=error.localizedDescription } }
    }
}
