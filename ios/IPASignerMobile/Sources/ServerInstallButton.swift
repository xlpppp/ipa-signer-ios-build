import SwiftUI

/// Single native OTA entry for every signed-version screen. The manifest is
/// obtained after confirmation and is never retained across a session change.
@MainActor struct ServerInstallButton: View {
    @ObservedObject var client: MobileAPIClient
    let jobID: String
    let title: String
    let version: String?
    let sourceEpoch: UUID
    var blocked = false
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var phase
    @State private var confirming = false
    @State private var requestID: UUID?
    @State private var message: String?

    private var current: Bool {
        sourceEpoch == client.signingSessionEpoch && client.catalog != nil
    }
    private var available: Bool {
        MobileSessionPolicy.permitsInstall(expected: sourceEpoch, current: client.signingSessionEpoch,
            authenticated: client.catalog != nil, foreground: phase == .active, cancelled: Task.isCancelled)
            && !blocked
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Button { confirming = true } label: {
                Label(requestID == nil ? "安装此版本" : "正在核对…", systemImage: "arrow.down.app")
            }.buttonStyle(.borderedProminent).disabled(!available || requestID != nil)
            if let message, current { Text(message).font(.caption).foregroundStyle(.secondary) }
        }
        .confirmationDialog("安装指定签名版本？", isPresented: $confirming, titleVisibility: .visible) {
            Button("确认调用系统安装") {
                guard available, requestID == nil else { return }
                message = nil; requestID = UUID()
            }
            Button("取消", role: .cancel) { }
        } message: {
            Text(title + (version.map { " · " + $0 } ?? "") + "。iOS 可能拒绝降级或要求授权，不保证安装成功或保留旧应用数据。")
        }
        .task(id: requestID) {
            if let id = requestID { await requestInstall(id) }
        }
        .onDisappear { cancelPending() }
        .onChange(of: client.signingSessionEpoch) { _ in cancelPending(); message = nil }
        .onChange(of: phase) { value in if value != .active { cancelPending() } }
    }
    private func cancelPending() { confirming = false; requestID = nil }
    private func requestInstall(_ id: UUID) async {
        defer { if requestID == id { requestID = nil } }
        guard available, requestID == id else { return }
        do {
            let target = try await client.serverInstallURL(jobID: jobID, expectedEpoch: sourceEpoch)
            guard available, requestID == id, !Task.isCancelled else { return }
            guard let target else { message = "当前版本没有可用的授权安装清单。"; return }
            // No await between the last scope check and handoff to the system.
            let accepted: Bool = await withCheckedContinuation { continuation in
                message = "已向系统请求安装，请在设备上核对最终结果。"
                openURL(target) { result in continuation.resume(returning: result) }
            }
            guard current, requestID == id, !Task.isCancelled else { return }
            message = accepted ? "已请求系统安装，请在设备上核对最终结果。" : "系统未接受安装请求。"
        } catch {
            if current, requestID == id, !Task.isCancelled { message = error.localizedDescription }
        }
    }
}
