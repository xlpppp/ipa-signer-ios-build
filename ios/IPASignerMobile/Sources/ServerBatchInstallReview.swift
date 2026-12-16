import SwiftUI

/// OTA installation requires the user's explicit per-version system confirmation.
/// A review list is not a background multi-install worker or success receipt.
@MainActor struct ServerBatchInstallReview: View {
    let selection: ServerDownloadSelection
    @ObservedObject var client: MobileAPIClient
    @ObservedObject var vault: DocumentVault
    @Environment(\.dismiss) private var dismiss
    private var current: Bool { selection.epoch == client.signingSessionEpoch && client.catalog != nil && selection.kind == .signed }
    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("逐项打开所选签名版本并确认安装。每次由服务器重新提供有效安装清单，iOS 仍可能拒绝安装或降级。不会自动连续调用系统安装。") .font(.caption).foregroundStyle(.secondary)
                }
                if current {
                    Section("待审核 · \(selection.items.count) 个版本") {
                        ForEach(selection.items) { item in
                            NavigationLink {
                                ServerArtifactDetail(item:item,kind:.signed,client:client,vault:vault,sourceEpoch:selection.epoch)
                            } label: {
                                SignerSettingsRow(title:item.title+" · v"+item.version,symbol:"arrow.down.app",subtitle:item.bundle_id)
                            }
                        }
                    }
                } else { Text("服务器会话已变化，请返回重新选择。") }
            }.navigationTitle("批量安装审核")
            .toolbar { ToolbarItem(placement:.cancellationAction) { Button(signerTitle:"关闭") { dismiss() } } }
        }
    }
}
