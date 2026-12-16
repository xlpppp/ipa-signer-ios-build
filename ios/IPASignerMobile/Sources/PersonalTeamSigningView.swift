import SwiftUI

/// Single signing workspace, not a collection of separate diagnostics.
@MainActor struct PersonalTeamSigningView: View {
    @ObservedObject var vault: DocumentVault
    let accountAlias: String
    let teamID: String
    @ObservedObject private var model = SideSignAccountService.shared
    @ObservedObject private var installer = LocalDeviceInstaller.shared
    @ObservedObject private var renewal = LocalRenewalWorkspace.shared
    @State private var fileName = ""
    @State private var device = ""
    @State private var remap = true
    @State private var preview: PersonalSignRequest?
    @State private var previewing = false
    @State private var message: String?
    @State private var confirmation = false
    @State private var confirmCertificateRecovery = false
    @State private var output: URL?
    @State private var outputIdentity: LocalFileDeletionApproval?
    @State private var expiry: Date?
    @State private var record: PersonalProvisionRecord?
    @State private var automatic = false
    @State private var confirmInstall = false
    private var candidates: [VaultFile] {
        vault.files.filter { $0.suffix == "ipa" && !$0.name.hasSuffix(".experimental.ipa") && ["user-original", "unclassified", "server-original"].contains(vault.classification($0)) }
    }
    private var active: Bool { model.alias == accountAlias && model.teams.contains { $0.identifier == teamID } }
    private var busy: Bool { previewing || model.busy || installer.busy || renewal.busy }

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 12) {
                    Label("PERSONAL SIGNING", systemImage: "signature").font(.caption.weight(.semibold)).tracking(1.2)
                    Text("免费证书签名").font(.title2.bold())
                    Text("从原始 IPA 申请 Apple 开发授权，并在本机生成签名文件。")
                        .font(.subheadline).foregroundStyle(.secondary)
                    HStack {
                        VStack(alignment: .leading, spacing: 4) { Text("账户").font(.caption); Text(accountAlias).font(.headline) }
                        Spacer()
                        VStack(alignment: .trailing, spacing: 4) { Text("授权模式").font(.caption); Text("Personal Team").font(.headline) }
                    }.padding(.top, 4)
                }.foregroundStyle(.primary).padding(20).frame(maxWidth: .infinity, alignment: .leading)
                    .signerHero()
                    .listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 8, trailing: 0)).listRowBackground(Color.clear)
            }
            Section("01 · 应用与设备") {
                Picker("原始 IPA", selection: $fileName) {
                    Text("请选择本机文件").tag("")
                    ForEach(candidates) { file in Text(file.name).tag(file.name) }
                }
                TextField("当前设备 UDID", text: $device).textInputAutocapitalization(.never).autocorrectionDisabled()
                Button { Task { await installer.readDevice(); if let actual = installer.device { device = actual } } } label: { SignerActionLabel(title: "读取已配对设备 UDID", systemImage: "iphone.gen3") }
                NavigationLink { LocalInstallView(vault:vault) } label: { SignerActionLabel(title: "管理 Apple 配对文件", systemImage: "lock.shield") }
                Text("可从授权配对设备读取 UDID，也可手动输入；不连接 VPN 仍可签名并导出。")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("使用个人 Bundle ID 命名空间", isOn: $remap)
                Text(remap ? "同一团队及原始 ID 将始终得到相同的新 ID。新 ID 安装时不会继承原第三方应用的沙箱数据。" : "保留原 ID；只有 Apple 允许在此团队注册时才可申请，不会自动换 ID。")
                    .font(.caption).foregroundStyle(.secondary)
                Button { createPreview() } label: { SignerActionLabel(title: "读取组件及生成申请计划", systemImage: "list.bullet.rectangle.portrait") }
                    .disabled(fileName.isEmpty || device.isEmpty || !active)
            }.disabled(busy)
            if let preview {
                Section("02 · 组件与描述文件绑定") {
                    LabeledContent("组件数量", value: String(preview.plan.targetIDs.count))
                    ForEach(Array(preview.plan.sourceIDs.enumerated()), id: \.offset) { item in
                        let index = item.offset, source = item.element
                        VStack(alignment: .leading, spacing: 6) {
                            Text(index == 0 ? "主程序" : "扩展组件").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            Text(source).font(.caption.monospaced()).foregroundStyle(.secondary)
                            if source != preview.plan.targetIDs[index] {
                                Label(preview.plan.targetIDs[index], systemImage: "arrow.turn.down.right").font(.caption.monospaced())
                            }
                        }.padding(.vertical, 4)
                    }
                    Text("复用已有证书和登记资产；仅申请缺失的授权。Apple 不允许的特殊权限不会被伪造或自动移除。")
                        .font(.caption).foregroundStyle(.secondary)
                    Button { confirmation = true } label: {
                        SignerActionLabel(title: "申请授权并开始签名", systemImage: "checkmark.seal.fill").frame(maxWidth: .infinity)
                    }.buttonStyle(.borderedProminent).disabled(busy || !active)
                }
            }
            if busy || message != nil || output != nil {
                Section("03 · 任务结果") {
                    if busy { ProgressView(previewing ? "正在读取 IPA…" : (model.message ?? "正在处理…")) }
                    if let message { Text(message).font(.footnote).foregroundStyle(.secondary) }
                    if !busy, active, model.pendingCertificateTeam == teamID {
                        Button(signerTitle: "已核对 Apple 账户证书，允许再次申请") { confirmCertificateRecovery = true }
                        Text("仅在确认上次申请结果及账户证书配额后使用；不会删除或吊销任何证书。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if let output {
                        Label("已生成签名产物", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                        if let expiry { LabeledContent("Profile 最早到期", value: expiry.formatted(date: .abbreviated, time: .shortened)) }
                        if let record, let reference = record.installReference, outputIdentity?.unchanged == true {
                            NavigationLink { LocalInstallView(vault:vault,initialPersonalArtifact:reference) } label: { SignerActionLabel(title: "仅安装 / 更新已有应用", systemImage: "arrow.up.circle") }.disabled(busy)
                            NavigationLink { LocalSigningHistoryView(vault: vault, recordID: reference.id) } label: { SignerActionLabel(title: "查看本次签名历史", systemImage: "signature") }
                            Toggle("安装后自动续期（提前 48 小时）",isOn:$automatic).disabled(busy)
                            Button { confirmInstall = true } label: { SignerActionLabel(title: "首次安装并纳入续期管理", systemImage: "iphone.and.arrow.forward").frame(maxWidth:.infinity) }.buttonStyle(.borderedProminent).disabled(busy || record.outputSHA256 == nil)
                            if let message = renewal.message { Text(message).font(.caption).foregroundStyle(.secondary) }
                        }
                        Text("更新已有续期应用时，先完成安装，再在已安装应用中采用新回执，保留原计划和历史。") .font(.caption).foregroundStyle(.secondary)
                        if outputIdentity?.unchanged == true {
                            ShareLink(item: output) { Label("导出 IPA", systemImage: "square.and.arrow.up") }
                        } else { Text("原产物已移除或发生变化，请返回文件库核对。") .font(.caption).foregroundStyle(.orange) }
                        Text("尚未确认设备安装，不能视为续期成功。产物和历史记录保存在单机文件库。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }.navigationTitle("个人签名")
            .onAppear { vault.refresh() }
            .onChange(of: fileName) { _ in preview = nil }
            .onChange(of: device) { _ in preview = nil }
            .onChange(of: remap) { _ in preview = nil }
            .confirmationDialog("向 Apple 申请开发授权并签名？", isPresented: $confirmation, titleVisibility: .visible) {
                Button("确认申请并签名") { sign() }
                Button("取消", role: .cancel) { }
            } message: { Text("可能注册设备、App ID 或申请开发证书及描述文件；不会自动吊销证书或删除已有应用。") }
            .confirmationDialog("安装到已配对设备并保存续期策略？",isPresented:$confirmInstall,titleVisibility:.visible) {
                Button("确认安装") { if let record, outputIdentity?.unchanged == true { Task { await renewal.enroll(record,automatic:automatic,leadHours:48) } } }
                Button("取消",role:.cancel) { }
            } message: { Text("仅安装本次选定的签名 IPA，不重新申请 Apple 授权。需外部 LocalDevVPN；已有安装请先仅安装，再采用回执。") }
            .alert("已核对证书申请结果？", isPresented: $confirmCertificateRecovery) {
                Button("确认恢复申请") {
                    model.acknowledgeCertificateRequest(accountAlias: accountAlias, teamID: teamID)
                    message = model.message
                }
                Button("取消", role: .cancel) { }
            } message: { Text("如果 Apple 已创建证书但本机没有对应私钥，请先自行处理账户证书配额。") }
    }
    private func createPreview() {
        guard !busy, active, let file = candidates.first(where: { $0.name == fileName }) else { return }
        previewing = true; message = nil; preview = nil
        let source = file.url, account = accountAlias, team = teamID, selectedDevice = device, remapIDs = remap
        Task {
            defer { previewing = false }
            do {
                preview = try await Task.detached(priority: .userInitiated) {
                    try PersonalSignRequest.preview(source: source, accountAlias: account, team: team, remap: remapIDs, device: selectedDevice)
                }.value
            } catch { message = "无法生成申请计划。请检查设备 UDID、组件 ID，以及 IPA 是否属于受支持的普通应用。" }
        }
    }
    private func sign() {
        guard !busy, active, let request = preview else { return }
        message = nil; output = nil; outputIdentity = nil; expiry = nil; record = nil
        Task {
            record = await model.provisionAndSign(request, vault: vault)
            message = model.message; output = model.signedOutput; expiry = model.signedProfileExpiry
            outputIdentity = output.flatMap(LocalFileDeletionApproval.capture)
            await LocalOperationNotices.post(record == nil && output == nil ? .signingUnfinished : .signingPrepared)
        }
    }
}
