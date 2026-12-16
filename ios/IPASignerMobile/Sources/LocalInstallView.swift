import SwiftUI
import UniformTypeIdentifiers
import UIKit

@MainActor struct LocalInstallView: View {
    @ObservedObject var vault: DocumentVault
    var initialName: String = ""
    var initialArtifacts: [String: String] = [:]
    var initialReceiptID: UUID? = nil
    var initialPersonalArtifact: PersonalInstallReference? = nil
    @State private var focusedReceiptID: UUID?
    @Environment(\.scenePhase) private var phase
    @State private var seededSelection = false
    @ObservedObject private var model = LocalDeviceInstaller.shared
    @ObservedObject private var renewal = LocalRenewalWorkspace.shared
    @State private var renewalLinkRecords: [LocalInstallRecord]?
    @State private var renewalPublications: LocalReceiptProjection.PublicationIndex?
    @State private var selectedNames = Set<String>()
    @State private var batchRunning = false
    @State private var stopRequested = false
    @State private var cleanupID: UUID?
    @State private var retryID: UUID?
    @State private var confirmCleanup = false
    @State private var batchResults: [String:LocalInstallBatchOutcome] = [:]
    @State private var operationResults: [LocalInstallBatchOutcome] = []
    @State private var importer = false
    @State private var confirmInstall = false
    @State private var installApproval: LocalInstallApproval?
    @State private var historyQuery = ""
    @State private var artifactQuery = ""
    @State private var historyState = ""
    private var visibleRecords: [LocalInstallRecord] {
        guard let records = renewalLinkRecords else { return [] }
        let counts = Dictionary(grouping: records, by: \.id)
        return records.reversed().filter { record in
            counts[record.id]?.count == 1 &&
            (focusedReceiptID == nil || record.id == focusedReceiptID) &&
            (historyState.isEmpty || record.state.rawValue == historyState) &&
            RecordSearch.matches(historyQuery, fields: [record.artifactName, record.id.uuidString, record.team, record.build ?? "", record.personalRecordID?.uuidString ?? "", String(record.device.suffix(8))] + record.bundleIDs)
        }
    }
    private func batchReceipt(_ outcome: LocalInstallBatchOutcome) -> LocalInstallRecord? {
        guard let records = renewalLinkRecords else { return nil }
        return LocalInstallRecord.exactHistoryRecord(operationID: outcome.operationID,
            artifactName: outcome.artifact.url.lastPathComponent, records: records)
    }
    private func focusReceipt(_ id: UUID) {
        guard !busy else { return }
        reloadRenewalLinks()
        focusedReceiptID = id; historyQuery = ""; historyState = ""
        // Navigation does not select an artifact or change the chosen pairing.
    }
    private func linkedRenewal(_ record: LocalInstallRecord) -> LocalRenewalPlan? {
        guard renewal.plansReadable, let records = renewalLinkRecords,
              records.filter({ $0.id == record.id }) == [record],
              let id = record.personalRecordID, let item = renewalPublications?.exact(id) else { return nil }
        return LocalReceiptProjection.exactRenewalPlan(for: record, publication: item, plans: renewal.plans)
    }
    private func reloadRenewalLinks() {
        renewal.reload()
        renewalLinkRecords = try? model.recordedInstalls()
        renewalPublications = try? LocalReceiptProjection.PublicationIndex(history: vault.signHistory().load(),
                                                                          pending: vault.manualPublications().pending())
    }
    @State private var reviewID: UUID?
    @State private var confirmReview = false
    @State private var message: String?
    private var busy: Bool { batchRunning || model.busy }
    private var files: [VaultFile] { vault.files.filter { vault.classification($0) == "local-experimental-signed" && $0.name.hasSuffix(".experimental.ipa") } }
    private var visibleFiles: [VaultFile] { files.filter { RecordSearch.matches(artifactQuery, fields: [$0.name]) } }
    var body: some View {
        List {
            Section {
                VStack(alignment:.leading,spacing:12) {
                    Label("DEVICE WORKSPACE",systemImage:"iphone.gen3").font(.caption.weight(.semibold)).tracking(1.4)
                    Text("本机设备与安装").font(.title2.bold())
                    HStack {
                        VStack(alignment:.leading,spacing:4) { Text("Apple 配对").font(.caption); Text(model.selected == nil ? "未配置" : "已保存").font(.headline) }
                        Spacer()
                        VStack(alignment:.trailing,spacing:4) { Text("安装记录").font(.caption); Text(model.records.count,format:.number).font(.headline.monospacedDigit()) }
                    }
                    Text("签名和导出无需 VPN；安装使用外部 LocalDevVPN。") .font(.caption).foregroundStyle(.secondary)
                }.padding(20).foregroundStyle(.primary).frame(maxWidth:.infinity,alignment:.leading)
                    .signerHero()
                    .listRowInsets(EdgeInsets(top:8,leading:0,bottom:8,trailing:0)).listRowBackground(Color.clear)
            }
            if focusedReceiptID != nil { historySection }
            Section("01 · Apple 配对与连接") {
                ForEach(model.pairings) { item in
                    Button { model.select(item.id) } label: {
                        HStack { SignerActionLabel(title: item.label, icon: "ActionKey"); Spacer(); if model.selected == item.id { Image(systemName:"checkmark.circle.fill").foregroundStyle(.green) } }
                    }.disabled(busy)
                }
                Button { importer = true } label: { SignerActionLabel(title: "导入 Apple 配对文件", systemImage: "folder.badge.plus") }.disabled(busy)
                Button { Task { await model.readDevice() } } label: { SignerActionLabel(title: "读取设备 UDID", systemImage: "arrow.clockwise") }.disabled(busy || model.selected == nil)
                if let device = model.device {
                    LabeledContent("最近读取设备",value:"…"+String(device.suffix(8)))
                    Button(signerTitle: "复制完整 UDID") { UIPasteboard.general.string = device }
                }
                Text("使用电脑端由本人授权设备生成的 Lockdown 或 Remote Pairing 文件。保存于设备专属钥匙串，不上传、不因切换模式删除；不是电脑助手的六位配对码。") .font(.caption).foregroundStyle(.secondary)
            }
            Section("02 · 安装签名产物") {
                TextField("筛选签名文件名", text: $artifactQuery)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .disabled(busy)
                HStack {
                    Button(signerTitle: "选择当前结果") { retryID = nil; selectedNames.formUnion(visibleFiles.map(\.name)) }.buttonStyle(.borderless).disabled(visibleFiles.isEmpty)
                    Spacer(); Button(signerTitle: "清除选择") { retryID = nil; selectedNames.removeAll() }.buttonStyle(.borderless)
                }.disabled(busy)
                let missing = selectedNames.subtracting(Set(files.map(\.name)))
                if !missing.isEmpty {
                    Text("有 \(missing.count) 个已选产物不在当前文件库。")
                        .font(.caption).foregroundStyle(.orange)
                    Button("仅移除缺失产物的选择") {
                        selectedNames.subtract(missing); retryID = nil; installApproval = nil
                    }.disabled(busy)
                }
                Text("已选 \(selectedNames.count) 个 · 显示 \(visibleFiles.count)/\(files.count) 个文件")
                    .font(.caption).foregroundStyle(.secondary)
                if files.isEmpty { Text("暂无已签名 IPA").foregroundStyle(.secondary) }
                else if visibleFiles.isEmpty { Text("无匹配文件；已有选择保留。").foregroundStyle(.secondary) }
                ForEach(visibleFiles) { file in
                    Button {
                        retryID = nil
                        if selectedNames.contains(file.name) { selectedNames.remove(file.name) } else { selectedNames.insert(file.name) }
                    } label: {
                        HStack(alignment:.top,spacing:12) {
                            SignerGlyph(icon: selectedNames.contains(file.name) ? "ActionCheck" : "ActionUnselected").font(.title3).foregroundStyle(Color.accentColor)
                            VStack(alignment:.leading,spacing:5) {
                                Text(file.name).font(.subheadline.weight(.medium)).foregroundStyle(.primary)
                                if let result = batchResults[file.name], result.matches(pairing: model.selected, url: file.url) {
                                    let record = batchReceipt(result)
                                    Text(record.map { label($0.state) } ?? "本次未取得安装回执 · 原文件保留")
                                        .font(.caption).foregroundStyle(record?.state == .observed ? Color.green : Color.orange)
                                }
                            }; Spacer()
                        }.padding(.vertical,4)
                    }.buttonStyle(.plain).disabled(busy)
                }
                if retryID != nil { Label("历史产物重试 · 原设备及哈希核对",systemImage:"arrow.counterclockwise").font(.caption).foregroundStyle(.secondary) }
                Button { prepareInstall() } label: { SignerActionLabel(title: "安装所选 IPA（\(selectedNames.count)）", systemImage: "iphone.and.arrow.forward").frame(maxWidth:.infinity) }.buttonStyle(.borderedProminent).disabled(busy || selectedNames.isEmpty || model.selected == nil)
                Text("使用 1 MiB 分块传输，候选上限 4 GiB；实际受系统与设备空间限制。批量安装按顺序处理，遇到未知结果暂停，不卸载或清空应用。") .font(.caption).foregroundStyle(.secondary)
                if busy { ProgressView(model.message ?? "处理中…") }
                if batchRunning {
                    Button(signerTitle: stopRequested ? "已请求停止" : "停止后续安装") { stopRequested = true }.disabled(stopRequested)
                    Text("当前设备请求会正常结束，不会强制中断或重复提交。") .font(.caption).foregroundStyle(.secondary)
                }
                else if let status = message ?? model.message { Text(status).font(.footnote).foregroundStyle(.secondary) }
            }
            if !operationResults.isEmpty { operationResultsSection }
            if focusedReceiptID == nil { historySection }
        }.navigationTitle("本机安装").searchable(text: $historyQuery, prompt: "搜索安装记录、应用或设备尾号")
            .onAppear {
                vault.refresh(); model.reload(); reloadRenewalLinks()
                if !seededSelection {
                    seededSelection = true
                    focusedReceiptID = initialReceiptID
                    if !initialArtifacts.isEmpty {
                        selectedNames = Set(initialArtifacts.keys)
                        message = "已预选批次产物，请核对设备并确认；不会自动安装。"
                    } else if let reference = initialPersonalArtifact {
                        selectedNames = [reference.outputName]
                        message = "已预选个人签名产物，安装时核对原记录、摘要及设备；不会自动安装。"
                    } else if files.contains(where: {$0.name == initialName}) && selectedNames.isEmpty { selectedNames.insert(initialName) }
                }
            }
            .refreshable { vault.refresh(); model.reload(); reloadRenewalLinks() }
            .onChange(of: model.records) { _ in reloadRenewalLinks() }
            .fileImporter(isPresented:$importer,allowedContentTypes:[.item]) { result in if case .success(let url) = result { model.importPairing(url) } }
            .confirmationDialog("安装所选 IPA？",isPresented:$confirmInstall,titleVisibility:.visible) {
                Button("确认安装") { install() }; Button("取消",role:.cancel) { installApproval = nil }
            } message: { Text("已确认 \(installApproval?.files.count ?? 0) 个文件，仅安装到确认时选择的授权设备，不卸载或清空应用数据。") }
            .onDisappear { stopRequested = true; installApproval = nil; confirmInstall = false }
            .onChange(of: phase) { value in
                if value != .active {
                    stopRequested = true
                    installApproval = nil
                    confirmInstall = false
                    reviewID = nil; confirmReview = false; cleanupID = nil; confirmCleanup = false
                    renewalPublications = nil
                } else { reloadRenewalLinks() }
            }
            .confirmationDialog("清理上次未提交安装的暂存？",isPresented:$confirmCleanup,titleVisibility:.visible) {
                Button("清理暂存") { if let cleanupID { Task { do { try await model.retryTransferCleanup(cleanupID); message = model.message } catch { message = "暂存清理未完成；请检查配对连接。" } } } }
                Button("取消",role:.cancel) { }
            } message: { Text("只尝试移除该次任务的设备临时 IPA，不卸载应用、不删除原始文件。") }
            .confirmationDialog("已人工核对该次安装？",isPresented:$confirmReview,titleVisibility:.visible) {
                Button("确认，保留记录") { if let reviewID { model.acknowledgeReview(reviewID) } }; Button("取消",role:.cancel) { }
            } message: { Text("不会把未确认的安装或续期标记为成功。") }
    }
    @ViewBuilder private var operationResultsSection: some View {
        Section("本次安装操作结果") {
            let records = operationResults.compactMap { batchReceipt($0) }
            Text("已进入处理 \(operationResults.count) 项 · 回执确认 \(records.filter { $0.state == .observed }.count) 项 · 无唯一回执 \(operationResults.count - records.count) 项")
                .font(.caption).foregroundStyle(.secondary)
            ForEach(operationResults.reversed(), id: \.operationID) { outcome in
                VStack(alignment: .leading, spacing: 5) {
                    Text(outcome.artifact.url.lastPathComponent).font(.subheadline.weight(.medium))
                    let receipt = batchReceipt(outcome)
                    Label(receipt.map { label($0.state) } ?? "未取得唯一安装回执", systemImage: receipt?.state == .observed ? "checkmark.seal.fill" : "clock")
                        .font(.caption.weight(.medium)).foregroundStyle(receipt?.state == .observed ? Color.green : Color.secondary)
                    if !outcome.matches(pairing: model.selected, url: outcome.artifact.url) {
                        Text("配对或原文件身份已变化，仅保留历史结果。") .font(.caption2).foregroundStyle(.secondary)
                    }
                    if let receipt {
                        Button(signerTitle: "定位该次安装回执") { focusReceipt(receipt.id) }.buttonStyle(.borderless).disabled(busy)
                    } else { Text("未取得回执不代表未提交安装。") .font(.caption2).foregroundStyle(.orange) }
                }.padding(.vertical, 4)
            }
            Text("结果按具体操作保留，与文件筛选及当前配对分开；退出页面后请在持久化安装历史中查看。") .font(.caption).foregroundStyle(.secondary)
            Button(signerTitle: "清除本次操作结果展示") { operationResults.removeAll(); batchResults.removeAll() }.disabled(busy)
        }
    }
    @ViewBuilder private var historySection: some View {
        Section(focusedReceiptID == nil ? "03 · 安装历史" : "指定安装回执") {
            if focusedReceiptID != nil {
                Label("已定位指定安装回执", systemImage: "scope").font(.caption.weight(.medium))
                Button(signerTitle: "查看全部安装记录") { focusedReceiptID = nil; historyQuery = ""; historyState = "" }
            }
            NavigationLink { LocalDeviceAppsView(vault:vault) } label: { SignerActionLabel(title: "查看已安装应用", systemImage: "square.grid.2x2") }
            Picker("安装状态", selection: $historyState) {
                Text("全部状态").tag("")
                ForEach([LocalInstallRecord.State.transferring, .transferFailed, .installing, .acknowledged, .observed, .unknown, .reviewed], id: \.rawValue) { state in
                    Text(label(state)).tag(state.rawValue)
                }
            }
            if let records = renewalLinkRecords {
                Text("显示 \(visibleRecords.count) / \(records.count) 条记录").font(.caption).foregroundStyle(.secondary)
                if Set(records.map(\.id)).count != records.count {
                    Text("安装回执 ID 存在冲突；不展示重复身份的操作。") .font(.caption).foregroundStyle(.orange)
                }
                if visibleRecords.isEmpty { Text(focusedReceiptID == nil ? "没有匹配的安装记录" : "指定回执不可定位；未切换到其他记录。") .foregroundStyle(.secondary) }
            } else { Text("安装历史不可读取；不沿用旧回执。") .font(.caption).foregroundStyle(.orange) }
            ForEach(visibleRecords) { record in
                VStack(alignment:.leading,spacing:6) {
                    Text(record.bundleIDs.first ?? record.artifactName).font(.headline)
                    Label(label(record.state),systemImage:record.state == .observed ? "checkmark.seal.fill" : "clock").font(.caption.weight(.medium)).foregroundStyle(record.state == .observed ? Color.green : Color.secondary)
                    Text(record.created.formatted(date:.abbreviated,time:.shortened)+" · …"+String(record.device.suffix(8))).font(.caption).foregroundStyle(.secondary)
                    Text(record.artifactName).font(.caption).foregroundStyle(.secondary)
                    Text("操作 ID：" + record.id.uuidString).font(.caption2.monospaced()).textSelection(.enabled)
                    if let personalID = record.personalRecordID {
                        Label("个人证书记录 · " + String(personalID.uuidString.prefix(8)), systemImage: "person.crop.circle.badge.checkmark").font(.caption).foregroundStyle(.secondary)
                    }
                    if let build = record.build { LabeledContent("Build", value: build).font(.caption) }
                    if let file = files.first(where: { $0.name == record.artifactName }) {
                        Text("原文件名仍在库中 · 安装时核对原 SHA-256") .font(.caption).foregroundStyle(.secondary)
                        if file.size == 0 { Text("文件大小不可用，请检查原文件。") .font(.caption).foregroundStyle(.orange) }
                    } else { Text("原签名产物已不在文件库；历史回执保留。") .font(.caption).foregroundStyle(.orange) }
                    if record.state == .observed { Text("Profile 到期："+record.profileExpiry.formatted(date:.abbreviated,time:.shortened)).font(.caption) }
                    NavigationLink { LocalSigningHistoryView(vault: vault, receipt: record) } label: { SignerActionLabel(title: "查看关联签名历史", systemImage: "signature") }
                    NavigationLink { LocalReceiptHistoryView(vault: vault, origin: .installation(record)) } label: { SignerActionLabel(title: "查看该产物完整操作链", systemImage: "link") }
                    if let plan = linkedRenewal(record) {
                        NavigationLink { LocalFreeRenewalView(vault: vault, focusID: plan.id, attemptID: record.id) } label: { SignerActionLabel(title: "查看对应续期操作", systemImage: "calendar.badge.clock") }
                    } else if record.personalRecordID != nil {
                        Text("未匹配唯一的签名与续期尝试；不根据文件名推定关联。") .font(.caption).foregroundStyle(.secondary)
                    }
                    if record.state == .transferFailed {
                        Text("未提交安装；可选择原签名 IPA 重新安装。") .font(.caption).foregroundStyle(.secondary)
                        if !record.permitsRetry(in: renewalLinkRecords ?? []) { Text("已有较新的设备安装任务，历史重试已阻止。") .font(.caption).foregroundStyle(.orange) }
                        Button(signerTitle: "选择原产物重试") {
                            retryID = record.id; selectedNames = [record.artifactName]; message = "已选择历史产物，将核对原 SHA-256 及设备后重试。"
                        }.buttonStyle(.borderless).disabled(busy || !record.permitsRetry(in: renewalLinkRecords ?? []) || !files.contains(where:{$0.name == record.artifactName}))
                        Button(signerTitle: "尝试清理上次传输暂存") { cleanupID = record.id; confirmCleanup = true }.buttonStyle(.borderless).disabled(busy || model.selected == nil)
                    }
                    if record.state == .acknowledged { Button(signerTitle: "重新读取安装状态") { Task { do { _ = try await model.reconcile(record.id); message = "已读取安装状态。" } catch { message = "尚未取得完整安装回读证据。" } } }.buttonStyle(.borderless).disabled(busy) }
                    if record.unresolved { Button(signerTitle: "人工核对后保留记录") { reviewID = record.id; confirmReview = true }.buttonStyle(.borderless).disabled(busy) }
                }.padding(.vertical,4)
            }
        }
    }
    private func prepareInstall() {
        guard phase == .active, !busy, let pairing = model.selected else { return }
        vault.refresh(); model.reload()
        guard model.selected == pairing,
              let approval = LocalInstallApproval.captureSelection(pairing: pairing, retry: retryID, selected: selectedNames, available: files.map(\.url)) else {
            message = "文件或重试选择已变化，请重新选择。"; return
        }
        installApproval = approval; confirmInstall = true
    }
    private func install() {
        guard phase == .active, let approval = installApproval, !busy else { return }
        installApproval = nil
        vault.refresh(); model.reload()
        let queue = files.filter { selectedNames.contains($0.name) }
        guard queue.count == selectedNames.count, Set(queue.map(\.name)) == selectedNames,
              approval.matches(pairing: model.selected, retry: retryID, urls: Set(queue.map(\.url))) else {
            message = "配对、文件或选择已变化，未提交安装，请重新确认。"; return
        }
        let pairing = approval.pairing
        let retry = approval.retry
        message = nil; stopRequested = false; batchRunning = true
        Task { @MainActor in
            defer { batchRunning = false }
            var completed = 0
            for snapshot in approval.files {
                vault.refresh()
                guard phase == .active, model.selected == pairing, !stopRequested, !Task.isCancelled,
                      snapshot.unchanged, let file = files.first(where: { $0.url == snapshot.url }) else {
                    message = "设备或文件已变化，已停止后续安装，未处理项目保留选择。"; break
                }
                let operationID = UUID()
                let outcome = LocalInstallBatchOutcome(pairing: pairing, artifact: snapshot, operationID: operationID)
                batchResults[file.name] = outcome
                operationResults.append(outcome)
                do {
                    let expectedPersonal = initialPersonalArtifact.flatMap { $0.outputName == file.name ? $0 : nil }
                    let record = try await model.install(file,vault:vault,operationID:operationID,retryOperationID:retry, expectedArtifactDigest:initialArtifacts[file.name], expectedPersonal:expectedPersonal)
                    reloadRenewalLinks()
                    if record.state == .observed { completed += 1; selectedNames.remove(file.name); retryID = nil }
                    else { message = "安装回读未完成，剩余任务保留选择。"; break }
                } catch {
                    reloadRenewalLinks()
                    message = (error as? LocalizedError)?.errorDescription ?? "安装未完成，请核对原签名记录和文件；剩余任务保留选择。"; break
                }
            }
            if completed == queue.count { message = "已确认安装 \(completed) 个应用。" }
        }
    }
    private func label(_ state: LocalInstallRecord.State) -> String {
        switch state {
        case .transferring: return "传输中 / 未提交安装"
        case .transferFailed: return "传输失败 / 未提交安装"
        case .installing,.unknown: return "安装结果待核对"
        case .acknowledged: return "设备应答完成 · 待回读"
        case .observed: return "回执与授权集合已确认"
        case .reviewed: return "已人工核对 · 非成功回执"
        }
    }
}
