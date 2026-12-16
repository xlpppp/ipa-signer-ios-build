import SwiftUI

@MainActor struct ServerWebhookView: View {
    @ObservedObject var client: MobileAPIClient
    let sourceEpoch: UUID
    @State private var value: ServerWebhookStatus?
    @State private var busy = false
    @State private var message: String?
    private var currentSession: Bool { sourceEpoch == client.signingSessionEpoch && client.catalog != nil }
    var body: some View {
        List {
            if !currentSession {
                Text("服务器会话已切换，请返回设置。").foregroundStyle(.secondary)
            } else {
                Section("投递概况") {
                    if let value {
                        SignerSettingsRow(title:"Webhook",symbol:"bell.badge",value:value.enabled ? "已开启" : "已关闭")
                        SignerSettingsRow(title:"配置",symbol:"gearshape",value:value.configuration == "CONFIG_INVALID" ? "配置无效" : value.configuration == "READY" ? "已配置" : "未启用")
                        HStack { SignerMetric(title:"已投递",value:String(value.counts["delivered"] ?? 0)); SignerMetric(title:"等待/发送",value:String((value.counts["pending"] ?? 0)+(value.counts["sending"] ?? 0))); SignerMetric(title:"失败",value:String(value.counts["failed"] ?? 0)) }
                        Text("队列满时丢弃事件：\(value.dropped)。后台最多尝试 6 次，接收端按事件 ID 去重；不会重试签名任务。") .font(.caption).foregroundStyle(.secondary)
                    }
                    Button { Task { await refresh() } } label: { SignerActionLabel(title:"刷新投递记录",icon:"ActionRefresh") }.disabled(busy)
                    if busy { ProgressView() }
                    if let message { Text(message).font(.caption) }
                }
                if let value {
                    Section("最近 100 条事件") {
                        ForEach(value.deliveries) { row in
                            VStack(alignment:.leading,spacing:6) {
                                Text(row.topic == "signing.state" ? "签名状态" : "续签派发").font(.headline)
                                Text(row.result+" · "+row.state+" · 尝试 \(row.attempts) 次").font(.subheadline)
                                Text(Date(timeIntervalSince1970:TimeInterval(row.created_at)).formatted(date:.abbreviated,time:.shortened)).font(.caption)
                                Text(row.event_id).font(.caption2.monospaced()).foregroundStyle(.secondary)
                                if !row.last_code.isEmpty { Text(row.last_code).font(.caption2).foregroundStyle(.secondary) }
                            }.padding(.vertical,4)
                        }
                    }
                }
                Section { Text("地址与签名密钥由服务器管理员配置，手机端不下载密钥。续签已派发不等于已签名或已安装。") .font(.footnote).foregroundStyle(.secondary) }
            }
        }.navigationTitle("Webhook 通知")
            .task { await refresh() }.refreshable { await refresh() }
            .onChange(of:client.signingSessionEpoch) { _ in value = nil; message = nil }
    }
    private func refresh() async {
        guard currentSession, !busy else { return }; busy = true; defer { busy = false }
        do { let response = try await client.webhookStatus(expectedEpoch:sourceEpoch); guard currentSession else { return }; value = response; message = nil }
        catch { if currentSession { message = error.localizedDescription } }
    }
}
