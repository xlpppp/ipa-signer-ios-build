import SwiftUI

/// Device inventory is an explicit read-only operation. Cached snapshots are
/// labeled, scoped to the selected pairing, and never sent to the server.
@MainActor struct LocalDeviceAppsView: View {
    @ObservedObject var vault: DocumentVault
    @ObservedObject private var installer = LocalDeviceInstaller.shared
    @ObservedObject private var renewal = LocalRenewalWorkspace.shared
    @State private var query = ""
    @State private var managedOnly = false
    @State private var message: String?
    private var snapshot: LocalDeviceAppSnapshot? { installer.catalog?.pairingID == installer.selected ? installer.catalog : nil }
    @State private var renewalOnly = false
    private func plans(for app: LocalDeviceApplication, in snapshot: LocalDeviceAppSnapshot) -> [LocalRenewalPlan] {
        guard renewal.plansReadable else { return [] }
        return renewal.plans.filter { plan in
            LocalWorkspacePolicy.exactBinding(appID: app.id, applicationID: app.applicationID, device: snapshot.device, mainID: plan.bundleIDs.first, team: plan.personal?.teamID, boundDevice: plan.personal?.deviceID)
        }
    }
    private var rows: [LocalDeviceApplication] {
        guard let snapshot else { return [] }
        return snapshot.apps.filter { app in
            (!managedOnly || !snapshot.history(for:app,records:installer.records).isEmpty) &&
            (!renewalOnly || !plans(for: app, in: snapshot).isEmpty) &&
            RecordSearch.matches(query, fields: [app.name, app.id, app.version ?? "", app.build ?? ""])
        }
    }
    var body: some View {
        List {
            Section {
                VStack(alignment:.leading,spacing:14) {
                    Label("DEVICE APPLICATIONS",systemImage:"square.grid.2x2").font(.caption.weight(.semibold)).tracking(1.3)
                    Text("已安装应用").font(.title2.bold())
                    HStack(spacing:20) {
                        metric("设备应用",snapshot.map{String($0.apps.count)} ?? "—")
                        metric("本工具记录",snapshot.map{ snap in String(snap.apps.filter{!snap.history(for:$0,records:installer.records).isEmpty}.count) } ?? "—")
                    }
                    Text(snapshot.map{"设备 …"+String($0.device.suffix(8))+" · 快照 "+$0.observedAt.formatted(date:.abbreviated,time:.shortened)} ?? "尚未读取配对设备")
                        .font(.caption).foregroundStyle(.secondary)
                }.padding(20).foregroundStyle(.primary).frame(maxWidth:.infinity,alignment:.leading)
                    .signerHero()
                    .listRowInsets(EdgeInsets(top:8,leading:0,bottom:8,trailing:0)).listRowBackground(Color.clear)
            }
            Section {
                Button { refresh() } label: { SignerActionLabel(title: "读取当前设备应用", systemImage: "arrow.clockwise").frame(maxWidth:.infinity) }
                    .buttonStyle(.borderedProminent).disabled(installer.busy || renewal.busy || installer.selected == nil)
                if installer.busy { ProgressView(installer.message ?? "正在读取…") }
                if let message { Text(message).font(.caption).foregroundStyle(.secondary) }
                Toggle("仅显示本工具安装记录",isOn:$managedOnly)
                Toggle("仅显示已纳入续期",isOn:$renewalOnly).disabled(!renewal.plansReadable)
                if !renewal.plansReadable { Text("续期记录不可读，无法判断计划关联。").font(.caption).foregroundStyle(.orange) }
                Text("清单来自配对设备的只读查询；需要外部 LocalDevVPN。缓存并非实时安装证明，设备描述文件不等同于 App 内嵌授权。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("应用列表 · \(rows.count)") {
                if rows.isEmpty { Text(snapshot == nil ? "连接后读取应用清单" : "没有符合条件的应用").foregroundStyle(.secondary) }
                if let snapshot {
                    ForEach(rows) { app in
                        NavigationLink { LocalDeviceAppDetail(vault:vault,appID:app.id,pairingID:snapshot.pairingID) } label: {
                            HStack(spacing:12) {
                                Image(systemName:"app.fill").font(.title2).foregroundStyle(.blue)
                                    .frame(width:46,height:46).background(Color.blue.opacity(0.10),in:RoundedRectangle(cornerRadius:12))
                                VStack(alignment:.leading,spacing:5) {
                                    Text(app.name).font(.headline).lineLimit(1)
                                    Text(app.id).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                                    HStack(spacing:8) {
                                        Text(app.version.map{"版本 "+$0} ?? "版本未知")
                                        if !snapshot.history(for:app,records:installer.records).isEmpty { Text("有本机记录").foregroundStyle(.blue) }
                                    }.font(.caption2).foregroundStyle(.secondary)
                                    let linked = plans(for: app, in: snapshot)
                                    if !linked.isEmpty { Label("关联 \(linked.count) 个续期计划",systemImage:"calendar.badge.clock").font(.caption2).foregroundStyle(Color.accentColor) }
                                }
                            }.padding(.vertical,4)
                        }
                    }
                }
            }
        }.navigationTitle("应用管理").searchable(text:$query,prompt:"名称、Bundle ID、版本或 Build")
            .refreshable { await reloadDevice() }.onAppear { installer.reload(); vault.refresh(); renewal.reload() }
    }
    private func metric(_ title:String,_ value:String) -> some View {
        VStack(alignment:.leading,spacing:4) { Text(value).font(.title2.bold()).monospacedDigit(); Text(title).font(.caption).foregroundStyle(.secondary) }.frame(maxWidth:.infinity,alignment:.leading)
    }
    private func refresh() { Task { await reloadDevice() } }
    private func reloadDevice() async {
        guard !installer.busy,!renewal.busy else { return }
        do { _ = try await installer.refreshCatalog(); message = installer.message }
        catch { message = installer.message ?? "设备连接不可用；缓存已保留。" }
    }
}

@MainActor private struct LocalDeviceAppDetail: View {
    @ObservedObject var vault: DocumentVault
    let appID: String
    let pairingID: UUID
    @ObservedObject private var installer = LocalDeviceInstaller.shared
    @ObservedObject private var renewal = LocalRenewalWorkspace.shared
    @State private var automatic = false
    @State private var confirm = false
    @State private var expectedRecord: UUID?
    @State private var approvedAutomatic = false
    private var snapshot: LocalDeviceAppSnapshot? { installer.selected == pairingID && installer.catalog?.pairingID == pairingID ? installer.catalog : nil }
    var body: some View {
        List {
            if let snapshot, let app = snapshot.apps.first(where:{$0.id == appID}) {
                let history = snapshot.history(for:app,records:installer.records)
                let receipt = snapshot.matchedReceipt(for:app,records:installer.records)
                Section {
                    VStack(alignment:.leading,spacing:8) {
                        Label(app.name,systemImage:"app.fill").font(.title2.bold())
                        Text(app.id).font(.caption.monospaced()).textSelection(.enabled).foregroundStyle(.secondary)
                        LabeledContent("版本",value:app.version ?? "未知")
                        LabeledContent("Build",value:app.build ?? "未知")
                        LabeledContent("应用身份",value:app.applicationID ?? "未返回")
                        Text("设备快照："+snapshot.observedAt.formatted(date:.abbreviated,time:.shortened)).font(.caption).foregroundStyle(.secondary)
                    }.padding(.vertical,8)
                }
                Section("设备授权与安装证据") {
                    if let receipt {
                        Label("历史安装回执与快照匹配",systemImage:"checkmark.seal").foregroundStyle(.green)
                        LabeledContent("该次回执到期",value:receipt.profileExpiry.formatted(date:.abbreviated,time:.shortened))
                    } else { Text("无匹配的完整安装回执").foregroundStyle(.secondary) }
                    if snapshot.profiles == nil { Text("设备描述文件查询不可用").font(.caption).foregroundStyle(.orange) }
                    else if snapshot.grants(for:app).isEmpty { Text("未读取到该应用精确身份的设备授权").font(.caption).foregroundStyle(.secondary) }
                    ForEach(Array(snapshot.grants(for:app).enumerated()),id:\.offset) { row in
                        LabeledContent("设备授权 \(row.offset+1)",value:row.element.expiry.formatted(date:.abbreviated,time:.shortened))
                    }
                    Text("设备侧授权集合可能包含多个版本；这里不推断 App 当前嵌入描述文件或启动状态。") .font(.caption).foregroundStyle(.secondary)
                }
                Section("本机签名版本") {
                    NavigationLink { LocalDeviceSignedVersionsView(vault: vault, pairingID: pairingID, appID: appID) } label: {
                        SignerSettingsRow(title: "查看本机签名版本", symbol: "square.stack.3d.up", subtitle: "按当前应用身份比较版本及 Build")
                    }
                    if let receipt {
                        NavigationLink { LocalInstallView(vault: vault, initialReceiptID: receipt.id) } label: { SignerActionLabel(title: "核对匹配的安装回执", systemImage: "doc.text.magnifyingglass") }
                    }
                }
                Section("更新与续期") {
                    let linked = renewal.plansReadable ? renewal.plans.filter { plan in
                        LocalWorkspacePolicy.exactBinding(appID: app.id, applicationID: app.applicationID, device: snapshot.device, mainID: plan.bundleIDs.first, team: plan.personal?.teamID, boundDevice: plan.personal?.deviceID)
                    } : []
                    ForEach(linked) { plan in
                        NavigationLink { LocalFreeRenewalView(vault: vault, focusID: plan.id) } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Label("已关联续期 · " + plan.accountAlias, systemImage: "calendar.badge.clock")
                                Text(plan.installedExpiry.map { "计划记录期限：" + $0.formatted(date: .abbreviated, time: .shortened) } ?? "计划期限尚未确认").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    if !linked.isEmpty { Text("关联依据设备、Team 与 Bundle ID；计划期限不代表当前应用实际授权。") .font(.caption).foregroundStyle(.secondary) }
                    if let receipt, let personalID = receipt.personalRecordID, let record = try? PersonalProvisionRecord.load(personalID) {
                        NavigationLink { PersonalTeamSigningView(vault:vault,accountAlias:record.accountAlias,teamID:record.team) } label: { SignerActionLabel(title: "选择新 IPA 并签名", systemImage: "arrow.up.circle") }
                        if linked.isEmpty { Toggle("加入后自动续期",isOn:$automatic).disabled(renewal.busy || !renewal.plansReadable) }
                        else { Text("更新现有计划时保留自动续期开关与提前时间；在续期计划中单独修改。") .font(.caption).foregroundStyle(.secondary) }
                        Button { expectedRecord = receipt.id; approvedAutomatic = automatic; confirm = true } label: { SignerActionLabel(title: "采用已有安装回执", systemImage: "calendar.badge.checkmark").frame(maxWidth:.infinity) }
                            .buttonStyle(.borderedProminent).disabled(renewal.busy || installer.busy)
                        Text("会重新读取设备，并按确认的账户、设备及应用 ID 纳入续期。若原始 IPA 已更新，仅在相同身份下更新续期源，旧源与历史保留。") .font(.caption).foregroundStyle(.secondary)
                    }
                    NavigationLink { LocalFreeRenewalView(vault:vault) } label: { SignerActionLabel(title: "续期计划", systemImage: "calendar") }
                    if renewal.busy { ProgressView(renewal.message ?? "处理中…") }
                    else if let message = renewal.message { Text(message).font(.caption).foregroundStyle(.secondary) }
                }
                Section("本机安装记录") {
                    if history.isEmpty { Text("暂无本工具安装历史").foregroundStyle(.secondary) }
                    ForEach(history) { record in
                        VStack(alignment:.leading,spacing:5) {
                            Text(record.artifactName).font(.subheadline.weight(.medium))
                            Text(record.created.formatted(date:.abbreviated,time:.shortened)+" · Build "+(record.build ?? "未知")).font(.caption).foregroundStyle(.secondary)
                            Text(record.state == .observed ? "历史回执已确认" : (record.unresolved ? "结果待确认" : "非成功回执")).font(.caption).foregroundStyle(record.state == .observed ? Color.green : Color.secondary)
                            NavigationLink { LocalSigningHistoryView(vault: vault, receipt: record) } label: { SignerActionLabel(title: "查看关联签名产物", systemImage: "signature") }
                        }
                    }
                }
            } else { Text("设备已切换或该应用不在当前快照中。").foregroundStyle(.secondary) }
        }.navigationTitle("应用详情")
            .confirmationDialog("采用该次安装及续期源？",isPresented:$confirm,titleVisibility:.visible) {
                Button("确认并保留历史") {
                    if let expectedRecord, snapshot?.pairingID == pairingID {
                        Task { await renewal.adoptInstalled(appID:appID,expectedRecord:expectedRecord,vault:vault,automatic:approvedAutomatic,allowSourceUpdate:true) }
                    }
                }
                Button("取消",role:.cancel) { }
            } message: { Text("不重新安装或申请证书；相同应用身份的已确认新版本可替换续期源，原记录与已有计划策略保留。") }
    }
}
