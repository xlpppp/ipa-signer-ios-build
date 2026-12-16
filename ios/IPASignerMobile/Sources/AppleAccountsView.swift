import SwiftUI

struct AppleAccountInventory: Decodable {
    let schema: Int
    let accounts: [AppleAccountStatus]
    let readOnly: Bool
    let renewalOperationEnabled: Bool
}

struct AppleAccountStatus: Decodable, Identifiable {
    let alias: String
    let provider: String
    let items: [AppleSigningAsset]
    let renewalMode: String
    let autoRenewal: Bool
    let errorCode: String?
    var id: String { alias }
}

struct AppleSigningAsset: Decodable, Identifiable {
    let type: String
    let name: String
    let expirationDate: String?
    let daysRemaining: Int?
    let status: String
    var id: String { type + ":" + name + ":" + (expirationDate ?? "") }
}

struct AppleProfilePlan: Decodable {
    let schema: Int
    let accountAlias: String
    let bundleId: String
    let state: String
    let allowsNewProfile: Bool
    let automaticRenewal: Bool
    let approvalSha256: String
    let certificates: [AppleEligibleCertificate]
    let profiles: [AppleExistingProfile]
}

struct AppleEligibleCertificate: Decodable, Identifiable {
    let resourceId: String
    let displayName: String
    let daysRemaining: Int
    var id: String { resourceId }
}

struct AppleExistingProfile: Decodable, Identifiable {
    let resourceId: String
    let name: String
    let daysRemaining: Int?
    let state: String
    var id: String { resourceId }
}


struct AppleRenewalReview: Decodable {
    let schema: Int
    let accountAlias: String
    let componentCount: Int
    let status: String
    let components: [AppleRenewalComponent]
    let nextReviewInDays: Int
    let autoRenewalPerformed: Bool
    let appleApiWritePerformed: Bool
}

struct AppleRenewalComponent: Decodable, Identifiable {
    let bundleId: String
    let status: String
    let reasonCode: String
    let profileDaysRemaining: Int?
    let certificateDaysRemaining: Int?
    let manualReviewRequired: Bool
    let verifiedCertificateLinkage: Bool?
    var id: String { bundleId }
}

struct AppleAccountsView: View {
    @ObservedObject var client: MobileAPIClient
    @State private var info: AppleAccountInventory?
    @State private var error: String?
    @State private var loading = false
    @State private var enterpriseAlias = ""
    @State private var bundleID = ""
    @State private var profilePlan: AppleProfilePlan?
    @State private var profileError: String?
    @State private var certificateChoice = ""
    @State private var renewalIDs = ""
    @State private var renewalReview: AppleRenewalReview?
    @State private var renewalError: String?
    @State private var reminderPending = false
    @State private var reminderBusy = false
    @State private var reminderMessage: String?

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 12) {
                    Label("DEVELOPER ACCOUNTS", systemImage: "person.crop.circle.badge.checkmark").font(.caption.weight(.semibold)).tracking(1.3)
                    Text("开发者账户与续签").font(.title2.bold())
                    if let info {
                        let assets = info.accounts.flatMap(\.items)
                        HStack(spacing: 20) {
                            overviewMetric("账户", info.accounts.count)
                            overviewMetric("签名资产", assets.count)
                            overviewMetric("30 天内到期", assets.filter { ($0.daysRemaining ?? Int.max) <= 30 }.count)
                        }
                    }
                    Text("集中查看证书、描述文件与到期状态；Apple 写操作仍由授权管理员执行。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .foregroundStyle(.primary).padding(20).frame(maxWidth: .infinity, alignment: .leading)
                .signerHero()
                .listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 8, trailing: 0)).listRowBackground(Color.clear)
            }
            Section("访问及安全") {
                Text("企业开发者账户及 App Store Connect API Key 由私有服务器独立配置；客户端不保存或接收 .p8 私钥、P12、Apple ID 密码。")
                    .font(.footnote)
                Text("到期提示属于只读监控。证书或 Profile 的续签、签发与新设备授权需要 Apple 正式 API 权限及单独审批。")
                    .font(.footnote).foregroundStyle(.orange)
                Button(signerTitle: "刷新账户状态") { Task { await load() } }
                    .disabled(loading)
                if loading { ProgressView("正在获取…") }
                if let error { Text(error).font(.caption).foregroundStyle(.orange) }
            }
            Section("企业证书申请与更新") {
                VStack(alignment: .leading, spacing: 12) {
                    Label("新建分发证书", systemImage: "signature").font(.headline)
                    Label("生成加密私钥与 CSR（证书签名请求）", systemImage: "1.circle.fill")
                    Label("管理员通过 Apple 授权申请证书", systemImage: "2.circle.fill")
                    Label("核对 Team 与公钥，生成独立 P12", systemImage: "3.circle.fill")
                    Label("上传匹配的主 / 扩展描述文件", systemImage: "4.circle.fill")
                    Text("电脑或服务器终端执行，保留旧配置。手机不获取私钥或 P12；Apple API 写操作需管理员显式开启。")
                        .font(.caption).foregroundStyle(.secondary)
                }.padding(.vertical, 6)
                ShareLink(item: "企业证书更新：使用 ios/ci/apple_certificate_cli.py 的 prepare / issue / recover 流程。参阅 ios/ci/APPLE_CERTIFICATE_WORKFLOW.md。先生成 CSR，再由管理员在 Apple Developer Portal 或授权 API 申请证书；核对后生成 P12，创建独立签名配置。不要撤销旧证书或共享私钥。") {
                    Label("共享管理员操作指引", systemImage: "square.and.arrow.up")
                }
            }
            Section("个人开发者 / Personal Team") {
                Text("使用 Mac 上已登录 Apple Account 的 Xcode 管理个人开发签名。主程序和扩展需分别具备合法授权；免费 Personal Team 的权限不等同于企业或 Ad Hoc 分发权限。")
                    .font(.footnote)
                Text("支持电脑侧检查全组件描述文件、共同签名证书及最早到期时间。续签时由 Xcode 按团队权限重新构建；本机不保存 Apple ID 密码。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            RenewalWatchList()
            Section("本地续签检查提醒") {
                Text(reminderPending ? "已有待触发的检查提醒。" : "当前没有待触发的检查提醒。")
                    .font(.footnote)
                if let review = renewalReview {
                    Button(signerTitle: "按检查结果设置提醒（\(review.nextReviewInDays) 天）") {
                        Task { await scheduleReminder(days: review.nextReviewInDays) }
                    }.disabled(reminderBusy || loading)
                } else {
                    Text("先获取全组件续签检查结果，再设置提醒。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if reminderPending {
                    Button(signerTitle: "取消检查提醒", role: .destructive) {
                        RenewalReminder.cancel()
                        reminderPending = false
                        reminderMessage = nil
                    }.disabled(reminderBusy)
                }
                if let reminderMessage { Text(reminderMessage).font(.caption) }
                Text("提醒仅触发本地通知，不执行 Apple 登录、续签、签名或安装；新提醒替换旧提醒。")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            if let info {
                let enterpriseAccounts = info.accounts.filter { $0.provider == "enterprise" }
                if !enterpriseAccounts.isEmpty {
                    Section("企业 In-House Profile 预检") {
                        Picker("开发团队账户", selection: $enterpriseAlias) {
                            Text("请选择").tag("")
                            ForEach(enterpriseAccounts) { account in
                                Text(account.alias).tag(account.alias)
                            }
                        }
                        TextField("精确 Bundle ID，例如 com.example.product", text: $bundleID)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                        Button(signerTitle: "检查现有证书与 Profile") { Task { await checkProfile() } }
                            .disabled(loading || enterpriseAlias.isEmpty || bundleID.isEmpty)
                        if let profileError {
                            Text(profileError).font(.footnote).foregroundStyle(.orange)
                        }
                        if let plan = profilePlan {
                            Text(plan.allowsNewProfile ? "可提交管理员申请" : plan.state).font(.subheadline.weight(.semibold))
                            Text("有效分发证书：\(plan.certificates.count)；现有 Profile：\(plan.profiles.count)")
                                .font(.footnote)
                            ForEach(plan.certificates) { certificate in
                                Text("证书：\(certificate.displayName) · 剩余 \(certificate.daysRemaining) 天")
                                    .font(.caption)
                            }
                            ForEach(plan.profiles) { profile in
                                Text("Profile：\(profile.name) · \(profile.state)")
                                    .font(.caption)
                            }
                            if plan.allowsNewProfile && !plan.certificates.isEmpty {
                                Picker("申请使用的现有证书", selection: $certificateChoice) {
                                    Text("请选择").tag("")
                                    ForEach(plan.certificates) { cert in Text(cert.displayName).tag(cert.resourceId) }
                                }
                                LabeledContent("审批摘要") {
                                    Text(plan.approvalSha256).font(.caption2.monospaced()).textSelection(.enabled).multilineTextAlignment(.trailing)
                                }
                                if plan.certificates.contains(where: { $0.resourceId == certificateChoice }) {
                                    ShareLink(item: approvalHandoff(plan)) { Label("共享申请信息给管理员", systemImage: "square.and.arrow.up") }
                                }
                                Text("共享内容仅含账户别名、Bundle ID、证书资源 ID 与审批 SHA256，不含密钥或密码。管理员须重新读取计划后提交申请。")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Text("仅生成只读申请计划。创建新的 Apple Profile 必须由服务器管理员在本机使用独立 CLI 审核确认；不自动续签、签名或安装。")
                                .font(.caption).foregroundStyle(.orange)
                        }
                    }
                    Section("主 App 与扩展续签检查") {
                        TextField("多个 Bundle ID 用英文逗号分隔", text: $renewalIDs, axis: .vertical)
                            .lineLimit(2...4).textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Button(signerTitle: "检查全组件到期状态") { Task { await checkRenewal() } }
                            .disabled(loading || enterpriseAlias.isEmpty || renewalIDs.isEmpty)
                        if let renewalError { Text(renewalError).font(.footnote).foregroundStyle(.orange) }
                        if let renewalReview {
                            LabeledContent("总体状态", value: renewalReview.status)
                            Text("下次检查建议：\(renewalReview.nextReviewInDays) 天后")
                                .font(.caption).foregroundStyle(.secondary)
                            ForEach(renewalReview.components) { item in
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(item.bundleId).font(.subheadline.monospaced())
                                    Text("\(item.status) · \(item.reasonCode)")
                                        .font(.caption).foregroundStyle(item.manualReviewRequired ? Color.orange : Color.secondary)
                                    if let days = item.profileDaysRemaining {
                                        Text("Profile 剩余 \(days) 天").font(.caption2)
                                    }
                                    Text(item.verifiedCertificateLinkage == true
                                         ? "Profile 与证书关联已核对（仍须独立核验 P12）"
                                         : "Profile 与证书关联未证明，不允许自动续签")
                                        .font(.caption2)
                                        .foregroundStyle(item.verifiedCertificateLinkage == true ? Color.secondary : Color.orange)
                                }
                            }
                            Text("只读续签评估；不会自动操作 Apple 账户、签名或安装。")
                                .font(.caption).foregroundStyle(.orange)
                        }
                    }
                }
            }
            if let info {
                ForEach(info.accounts) { account in
                    Section(account.alias + " · " + account.provider) {
                        if let code = account.errorCode {
                            Text("账户查询失败：" + code).foregroundStyle(.orange)
                        } else if account.items.isEmpty {
                            Text("无可显示证书或 Profile").foregroundStyle(.secondary)
                        }
                        ForEach(account.items) { asset in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(asset.name).font(.subheadline.bold())
                                HStack {
                                    Text(asset.type == "profile" ? "Profile" : "证书")
                                    Spacer()
                                    Text(asset.status)
                                }.font(.caption)
                                .foregroundStyle(asset.status == "EXPIRED" || asset.status == "RENEWAL_REVIEW"
                                                 ? Color.orange : Color.secondary)
                                if let value = asset.expirationDate {
                                    Text("有效期：" + value).font(.caption2.monospaced())
                                }
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("开发者账户")
        .task {
            reminderPending = await RenewalReminder.pending()
            if info == nil { await load() }
        }
        .refreshable { await load() }
        .onChange(of: client.signingSessionEpoch) { _ in
            info = nil; enterpriseAlias = ""; bundleID = ""; renewalIDs = ""
            renewalReview = nil; profilePlan = nil; certificateChoice = ""
            error = nil; profileError = nil; renewalError = nil; loading = false
            Task { await load() }
        }
        .onChange(of: enterpriseAlias) { _ in renewalReview = nil; profilePlan = nil; certificateChoice = "" }
        .onChange(of: renewalIDs) { _ in renewalReview = nil }
        .onChange(of: bundleID) { _ in profilePlan = nil; certificateChoice = "" }
    }

    private func overviewMetric(_ label: String, _ value: Int) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(String(value)).font(.system(.title3, design: .rounded).weight(.semibold)).monospacedDigit()
            Text(label).font(.caption2).foregroundStyle(.secondary)
        }
    }

    private func approvalHandoff(_ plan: AppleProfilePlan) -> String {
        ["IPA Signer · 企业 Profile 申请资料（只读计划，非批准）",
         "account_alias=\(plan.accountAlias)", "bundle_id=\(plan.bundleId)",
         "certificate_resource_id=\(certificateChoice)", "approval_sha256=\(plan.approvalSha256)",
         "请在管理员电脑重新获取当前计划并审核；此信息不会自动签发或续签。"].joined(separator: "\n")
    }

    @MainActor private func scheduleReminder(days: Int) async {
        guard !reminderBusy else { return }
        reminderBusy = true
        defer { reminderBusy = false }
        do {
            try await RenewalReminder.schedule(days: days)
            reminderPending = await RenewalReminder.pending()
            reminderMessage = reminderPending ? "已设置检查提醒。" : "未检测到待触发提醒。"
        } catch {
            reminderMessage = error.localizedDescription
            reminderPending = await RenewalReminder.pending()
        }
    }

    @MainActor private func checkProfile() async {
        guard !loading else { return }
        let epoch = client.signingSessionEpoch
        loading = true
        defer { if epoch == client.signingSessionEpoch { loading = false } }
        let alias = enterpriseAlias
        let bid = bundleID.trimmingCharacters(in: .whitespaces)
        profilePlan = nil; certificateChoice = ""; profileError = nil
        do {
            let result = try await client.fetchAppleProfilePlan(accountAlias: alias, bundleID: bid)
            guard epoch == client.signingSessionEpoch, alias == enterpriseAlias, bid == bundleID.trimmingCharacters(in: .whitespaces) else { return }
            profilePlan = result
            certificateChoice = ""
            profileError = nil
        } catch {
            guard epoch == client.signingSessionEpoch, alias == enterpriseAlias, bid == bundleID.trimmingCharacters(in: .whitespaces) else { return }
            profilePlan = nil; certificateChoice = ""
            profileError = "无法验证账户资源。请确认 API 权限、网络连接和精确 App ID 已注册。"
        }
    }

    @MainActor private func checkRenewal() async {
        guard !loading else { return }
        let epoch = client.signingSessionEpoch
        loading = true
        defer { if epoch == client.signingSessionEpoch { loading = false } }
        let alias = enterpriseAlias
        let input = renewalIDs
        renewalReview = nil; renewalError = nil
        let ids = input.split(separator: ",").map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        do {
            let result = try await client.fetchAppleRenewalReview(accountAlias: alias, bundleIDs: ids)
            guard alias == enterpriseAlias, input == renewalIDs, epoch == client.signingSessionEpoch else { return }
            renewalReview = result
            renewalError = nil
        } catch {
            guard alias == enterpriseAlias, input == renewalIDs, epoch == client.signingSessionEpoch else { return }
            renewalReview = nil
            renewalError = "续签检查不可用，请确认启用只读接口、授权账户和实际 Bundle ID。"
        }
    }

    @MainActor private func load() async {
        guard !loading else { return }
        let epoch = client.signingSessionEpoch
        loading = true; info = nil; profilePlan = nil; certificateChoice = ""; renewalReview = nil
        defer { if epoch == client.signingSessionEpoch { loading = false } }
        do {
            let fresh = try await client.fetchAppleAccounts()
            guard epoch == client.signingSessionEpoch else { return }
            info = fresh
            let eligible = fresh.accounts.filter { $0.provider == "enterprise" && $0.errorCode == nil }
            if !eligible.contains(where: { $0.alias == enterpriseAlias }) { enterpriseAlias = eligible.count == 1 ? eligible[0].alias : "" }
            error = nil
        } catch {
            guard epoch == client.signingSessionEpoch else { return }
            self.error = "只读账户接口不可用或未启用，请检查私有服务器的 APPLE_ACCOUNT_INVENTORY_ENABLED 和 API 密钥权限。"
        }
    }
}
