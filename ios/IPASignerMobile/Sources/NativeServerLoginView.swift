import SwiftUI

@MainActor struct NativeServerLoginView: View {
    @ObservedObject var client: MobileAPIClient
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var username = "admin"
    @State private var password = ""
    @State private var otp = ""
    @State private var needsFactor = false
    @State private var busy = false
    @State private var message: String?
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        SignerIcon(symbol: "checkmark.shield.fill", size: 52)
                        Text("服务器账户").font(.title2.bold())
                        Text("通过原生 API 登录，密码不保存。仅与当前配置的 HTTPS 服务器通信。").font(.subheadline).foregroundStyle(.secondary)
                    }.padding(.vertical, 10)
                }
                if client.catalog == nil {
                    Section("身份验证") {
                        TextField("用户名", text: $username).textContentType(.username).textInputAutocapitalization(.never).autocorrectionDisabled()
                        SecureField("密码", text: $password).textContentType(.password)
                        SecureField(needsFactor ? "必填：动态码或恢复码" : "动态码或恢复码（可选）", text: $otp).textContentType(.oneTimeCode).textInputAutocapitalization(.never).autocorrectionDisabled()
                        Button { Task { await login() } } label: { SignerActionLabel(title: "登录", icon: "ActionLogin").frame(maxWidth: .infinity) }
                            .buttonStyle(.borderedProminent).disabled(busy || username.isEmpty || password.isEmpty || (needsFactor && otp.isEmpty))
                    }.disabled(busy)
                    .onChange(of: username) { _ in needsFactor = false; otp = ""; message = nil }
                } else {
                    Section("当前会话") {
                        Label("已登录", systemImage: "checkmark.seal.fill").foregroundStyle(.green)
                        Button(role: .destructive) { Task { await logout() } } label: { SignerActionLabel(title: "退出登录", icon: "ActionLogout") }.disabled(busy)
                    }
                }
                if busy { ProgressView("正在连接…") }
                if let message { Text(message).font(.footnote).foregroundStyle(.orange) }
            }.navigationTitle("登录").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button(signerTitle: "关闭") { dismiss() }.disabled(busy) } }
        }.interactiveDismissDisabled(busy).onDisappear { password = ""; otp = "" }
        .onChange(of: phase) { value in if value == .background { password = ""; otp = "" } }
    }
    private func login() async {
        guard phase == .active, !busy, !needsFactor || !otp.isEmpty else { return }
        busy = true; defer { busy = false }; message = nil
        let secret = password, factor = otp; password = ""; otp = ""
        do { try await client.loginNative(username: username, password: secret, otp: factor); needsFactor = false; dismiss() }
        catch MobileAPIError.twoFactorRequired { needsFactor = true; message = "此账户需要双重认证，请重新输入密码及动态码或恢复码。" }
        catch { message = "登录未完成。请核对用户名、密码、动态码及服务器版本。" }
    }
    private func logout() async {
        busy = true; defer { busy = false }; message = nil
        do { try await client.logoutNative(); dismiss() }
        catch { message = "退出未确认，请检查服务器连接后重试。" }
    }
}
