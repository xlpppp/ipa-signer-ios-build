import SwiftUI
import SideSign

@MainActor struct PersonalTeamAccountView: View {
    @ObservedObject var vault: DocumentVault
    @ObservedObject private var model = SideSignAccountService.shared
    @ObservedObject private var renewal = LocalRenewalWorkspace.shared
    private var actionsLocked: Bool { model.busy || renewal.busy }
    @AppStorage("ipaSigner.local.anisette.custom.v1") private var customJSON = "[]"
    @AppStorage("ipaSigner.local.anisette.selected.v1") private var selected = ""
    let focusedPlan: LocalRenewalPlan?
    @State private var alias = ""
    init(vault: DocumentVault, renewalPlan: LocalRenewalPlan? = nil) {
        self.vault = vault; focusedPlan = renewalPlan
        _alias = State(initialValue: renewalPlan?.accountAlias ?? "")
    }
    @State private var appleID = ""
    @State private var password = ""
    @State private var code = ""
    @State private var teamID = ""
    @State private var action: Task<Void, Never>?
    private var endpoint: AnisetteEndpoint? {
        let entries = AnisetteEndpoint.presets + ((try? JSONDecoder().decode([AnisetteEndpoint].self, from: Data(customJSON.utf8))) ?? [])
        if let existing = entries.first(where: { $0.id == selected }) { return existing }
        if let bound = model.savedAccounts.first(where: { $0.id == alias && $0.endpoint == selected }), let origin = bound.endpoint {
            return try? AnisetteEndpoint.custom(name: "账户绑定服务器", address: origin)
        }
        return nil
    }
    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    Label("PERSONAL TEAM", systemImage: "person.crop.circle.badge.checkmark").font(.caption.weight(.semibold)).tracking(1.3)
                    Text("Apple 个人开发者").font(.title2.bold())
                    Text(model.alias == nil ? "连接免费开发账户，管理本机签名授权。" : "当前账户：" + (model.alias ?? "")).font(.subheadline)
                    HStack(spacing: 12) {
                        metric("免费团队", model.teams.count)
                        metric("证书", model.inventoryTeamID == teamID ? model.inventory?.certificates : nil)
                        metric("App ID", model.inventoryTeamID == teamID ? model.inventory?.appIDs : nil)
                    }
                }.foregroundStyle(.primary).padding(20).frame(maxWidth: .infinity, alignment: .leading)
                    .signerHero()
                    .listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 8, trailing: 0)).listRowBackground(Color.clear)
            }
            if let challenge = model.challenge {
                Section("Apple 双重认证") {
                    verification(challenge)
                    Button(signerTitle: "取消登录", role: .cancel) { model.cancelChallenge(); action?.cancel(); code = "" }
                }
            }
            if let focusedPlan {
                Section("续期认证恢复") {
                    Text(focusedPlan.sourceName).font(.headline)
                    LabeledContent("绑定账户", value: focusedPlan.accountAlias)
                    LabeledContent("绑定 Team", value: focusedPlan.personal?.teamID ?? "未绑定")
                    Text("先恢复此账户会话或重新登录；认证成功后，显式解除本计划暂停。不会自动重签或安装。").font(.caption).foregroundStyle(.secondary)
                }
            }
            savedAccountsSection
            Section("账户与 Anisette") {
                TextField("账户别名（英文或数字）", text: $alias).autocorrectionDisabled().textInputAutocapitalization(.never).disabled(actionsLocked || focusedPlan != nil)
                TextField("Apple ID", text: $appleID).keyboardType(.emailAddress).textContentType(.username).autocorrectionDisabled().textInputAutocapitalization(.never).disabled(actionsLocked)
                SecureField("Apple ID 密码", text: $password).textContentType(.password).disabled(actionsLocked)
                NavigationLink { AnisetteSettingsView() } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Anisette V3 服务器")
                        Text(endpoint?.name ?? "尚未选择").font(.caption).foregroundStyle(.secondary)
                    }
                }.disabled(actionsLocked)
                Button {
                    guard let endpoint else { return }
                    let loginAlias = alias, loginID = appleID, secret = password; password = ""
                    action = Task { await model.login(alias: loginAlias, appleID: loginID, password: secret, endpoint: endpoint) }
                } label: { SignerActionLabel(title: "登录 Apple 账户", systemImage: "person.badge.key.fill").frame(maxWidth: .infinity) }
                    .buttonStyle(.borderedProminent).disabled(actionsLocked || endpoint == nil || alias.isEmpty || appleID.isEmpty || password.isEmpty)
                Button(signerTitle: "恢复已有账户会话") {
                    let loginAlias = alias; action = Task { await model.restore(alias: loginAlias) }
                }.disabled(actionsLocked || alias.isEmpty)
                Text("密码和验证码不保存。会话及 ADI 数据仅存本机钥匙串；Anisette 不接收 Apple ID、密码、验证码或 Apple 会话。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !model.teams.isEmpty {
                Section("个人开发团队") {
                    Picker("选择团队", selection: $teamID) {
                        Text("请选择").tag("")
                        ForEach(model.teams) { team in Text(team.name.isEmpty ? team.identifier : team.name).tag(team.identifier) }
                    }.disabled(actionsLocked)
                    Button(signerTitle: "读取账户签名资产") { let id = teamID; action = Task { await model.readInventory(teamID: id) } }
                        .disabled(actionsLocked || teamID.isEmpty)
                    if let info = model.inventory, model.inventoryTeamID == teamID {
                        LabeledContent("已登记设备", value: String(info.devices))
                        LabeledContent("已登记 App ID", value: String(info.appIDs))
                        LabeledContent("现有证书", value: String(info.certificates))
                    }
                }
            }
            Section("签名与续期") {
                if let account = model.alias, !teamID.isEmpty, model.teams.contains(where: { $0.identifier == teamID }) {
                    NavigationLink { PersonalTeamSigningView(vault: vault, accountAlias: account, teamID: teamID) } label: {
                        Label("申请免费授权并签名 IPA", systemImage: "signature")
                    }.disabled(actionsLocked)
                }
                Text("选择免费团队后，可以为本机普通 IPA 注册设备、App ID、申请证书与描述文件并生成签名产物。本机安装及手动、自动续期已接入候选流程，仍需真机验证。")
                    .font(.footnote).foregroundStyle(.secondary)
                Text("联网签名与 P12 本机签名保持独立，不依赖 Apple ID 登录或 VPN。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if model.busy && model.challenge == nil { Section { ProgressView("正在与 Apple 通信…") } }
            if let message = model.message { Section { Text(message).font(.footnote) } }
        }.navigationTitle("个人开发者账户")
            .onAppear {
                model.reloadSavedAccounts(); renewal.reload()
                if let focusedPlan, let item = model.savedAccounts.first(where: { $0.id == focusedPlan.accountAlias }), let endpoint = item.endpoint { selected = endpoint }
            }
            .onChange(of: model.accountRevision) { _ in teamID = "" }
            .onChange(of: model.alias) { _ in teamID = "" }
            .onChange(of: model.challenge) { _ in code = "" }
            .onDisappear { action?.cancel(); model.cancelChallenge(); password = ""; code = "" }
    }
    private var savedAccountsSection: some View {
        Section("已保存账户") {
            if model.accountListUnavailable { Text("账户列表读取失败，原有会话保留。") .font(.caption).foregroundStyle(.orange) }
            if model.savedAccounts.isEmpty { Text("登录后可在这里切换账户。") .font(.caption).foregroundStyle(.secondary) }
            ForEach(model.savedAccounts.filter { focusedPlan == nil || $0.id == focusedPlan?.accountAlias }) { item in
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Label(item.id, systemImage: model.alias == item.id ? "person.crop.circle.badge.checkmark" : "person.crop.circle")
                            .font(.headline)
                        Spacer()
                        Text(model.alias == item.id ? "当前账户" : (item.sessionUsable ? "会话已保存" : "需重新登录"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if let endpoint = item.endpoint { Text(endpoint).font(.caption).foregroundStyle(.secondary) }
                    if item.sessionUsable && model.alias != item.id {
                        Button(signerTitle: "切换并验证会话") {
                            alias = item.id; appleID = ""; password = ""
                            action = Task { await model.restore(alias: item.id) }
                        }.buttonStyle(.borderless).disabled(actionsLocked)
                    }
                    Button(signerTitle: "使用原绑定重新登录") {
                        alias = item.id; appleID = ""; password = ""
                        if let endpoint = item.endpoint { selected = endpoint }
                    }.buttonStyle(.borderless).disabled(actionsLocked)
                }.padding(.vertical, 4)
            }
            if let account = model.alias {
                if let focusedPlan {
                    if account == focusedPlan.accountAlias, let team = focusedPlan.personal?.teamID {
                        Button(signerTitle: "仅解除此续期计划的认证暂停") {
                            renewal.resumeAuthentication(accountAlias: account, expectedPlan: focusedPlan)
                        }.disabled(actionsLocked || !renewal.plansReadable || !renewal.plans.contains(focusedPlan) || !model.verifiedTeams(for: account).contains(team))
                        if !renewal.plans.contains(focusedPlan) { Text("计划已变化，请返回续期列表重新选择。").font(.caption).foregroundStyle(.secondary) }
                    } else { Text("当前账户与该计划不匹配，请切换至绑定账户。").font(.caption).foregroundStyle(.orange) }
                } else {
                    Button(signerTitle: "恢复该账户认证暂停的续期计划") {
                        renewal.resumeAuthentication(accountAlias: account)
                    }.disabled(actionsLocked)
                }
                Button(signerTitle: "退出当前交互账户") { model.deactivate(); teamID = ""; password = ""; appleID = "" }.disabled(actionsLocked)
            }
            if let message = renewal.message { Text(message).font(.caption).foregroundStyle(.secondary) }
            Text("恢复会话会向 Apple 核实身份；退出当前账户不会删除原绑定或关闭已启用的后台续期。暂停自动续期请前往应用续期。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
    private func metric(_ label: String, _ count: Int?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(count.map { String($0) } ?? "—").font(.title2.bold()).monospacedDigit()
            Text(label).font(.caption).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
    @ViewBuilder private func verification(_ request: TwoFactorRequest) -> some View {
        switch request {
        case .selectDeliveryMethod(_, let numbers):
            Button(signerTitle: "发送至受信任设备") { model.respond(.requestTrustedDevice) }
            ForEach(numbers) { number in
                Button(signerTitle: "短信至 " + number.number) { model.respond(.requestSMS(phoneID: number.id)) }
                Button(signerTitle: "语音至 " + number.number) { model.respond(.requestVoice(phoneID: number.id)) }
            }
        case .trustedDevice(_), .sms(_, _, _), .voice(_, _, _):
            Text("输入 Apple 发送的六位验证码。验证码不会保存。") .font(.caption)
            SecureField("六位验证码", text: $code).keyboardType(.numberPad).textContentType(.oneTimeCode)
            Button(signerTitle: "提交验证码") { let value = code; code = ""; model.respond(.verificationCode(value)) }
                .disabled(code.count != 6 || !code.utf8.allSatisfy { (48...57).contains($0) })
        }
    }
}
