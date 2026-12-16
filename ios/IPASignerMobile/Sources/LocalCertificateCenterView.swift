import SwiftUI
import UniformTypeIdentifiers

// The list exposes only imported encrypted P12 filenames and decoded profile
// summaries, not a fabricated certificate identity or a verified trust claim.
@MainActor struct LocalCertificateCenterView: View {
    @State private var certificates: [URL] = []
    @State private var profiles: [LocalProfileLibrary.Summary] = []
    @State private var message: String?
    @State private var importPresented = false
    @State private var search = ""
    @State private var profileFilter = "all"
    @State private var removal: LocalProfileLibrary.Summary?
    @State private var confirmRemoval = false
    @State private var favoritesOnly = false
    @State private var editing: LocalProfileLibrary.Summary?
    @State private var editName = ""
    @State private var editFavorite = false
    @State private var editPresented = false
    private var visibleCertificates: [URL] {
        certificates.filter { RecordSearch.matches(search, fields: [$0.lastPathComponent]) }
    }
    private var visibleProfiles: [LocalProfileLibrary.Summary] {
        profiles.filter { group in
            let matches = profileFilter == "all" || (profileFilter == "valid" ? group.expiry > Date() : group.expiry <= Date())
            return matches && (!favoritesOnly || group.presentation.favorite) && RecordSearch.matches(search, fields: group.ids + [group.title, group.team, group.development ? "开发" : "分发"])
        }.sorted { if $0.presentation.favorite != $1.presentation.favorite { return $0.presentation.favorite }; return $0.expiry < $1.expiry }
    }
    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 14) {
                    Label("本机证书库", systemImage: "checkmark.shield.fill").font(.title2.bold())
                    HStack(spacing: 10) {
                        SignerMetric(title: "加密 P12", value: String(certificates.count))
                        SignerMetric(title: "描述文件组", value: String(profiles.count))
                    }
                    Button { importPresented = true } label: { SignerActionLabel(title: "导入证书与描述文件", systemImage: "plus.circle.fill").frame(maxWidth: .infinity) }.buttonStyle(.borderedProminent)
                }.padding(18).signerHero().listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0)).listRowBackground(Color.clear)
            }
            Section("加密证书容器") {
                if visibleCertificates.isEmpty { Text("暂无匹配 P12").foregroundStyle(.secondary) }
                ForEach(visibleCertificates, id: \.self) { file in
                    SignerSettingsRow(title: "P12 · " + String(file.deletingPathExtension().lastPathComponent.prefix(12)), symbol: "key.fill", color: .blue, subtitle: "本机加密容器 · 使用时输入密码")
                }
            }
            Section("组件描述文件") {
                Picker("有效期", selection: $profileFilter) {
                    Text("全部").tag("all"); Text("有效").tag("valid"); Text("过期").tag("expired")
                }.pickerStyle(.segmented)
                Toggle("仅收藏配置", isOn: $favoritesOnly)
                Text("显示 \(visibleProfiles.count) / \(profiles.count) 套配置").font(.caption).foregroundStyle(.secondary)
                if visibleProfiles.isEmpty { Text("暂无匹配组件配置").foregroundStyle(.secondary) }
                ForEach(visibleProfiles) { group in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(alignment: .top, spacing: 12) {
                            SignerIcon(symbol: "checkmark.shield", color: .indigo, size: 44)
                            VStack(alignment: .leading, spacing: 5) {
                                Label(group.title, systemImage: group.presentation.favorite ? "star.fill" : "doc.text").font(.headline)
                                Text("Team · " + group.team).font(.caption).foregroundStyle(.secondary)
                                Text((group.development ? "开发" : "分发") + " · \(group.ids.count) 个组件 · " + (group.commonDevices.map { "\($0) 台共同设备" } ?? "所有设备授权字段")).font(.caption).foregroundStyle(.secondary)
                                Text(group.expiry <= Date() ? "已过期" : "剩余 \(Int(ceil(group.expiry.timeIntervalSinceNow / 86400))) 天")
                                    .font(.caption.weight(.semibold)).foregroundStyle(group.expiry <= Date() ? Color.red : Color.green)
                            }
                            Spacer(minLength: 0)
                        }
                        DisclosureGroup("组件明细") {
                            ForEach(group.ids, id: \.self) { Text($0).font(.caption.monospaced()).textSelection(.enabled) }
                            LabeledContent("最早到期", value: group.expiry.formatted(date: .abbreviated, time: .omitted))
                            Button(signerTitle: "修改名称与收藏") {
                                editing = group; editName = group.presentation.name; editFavorite = group.presentation.favorite; editPresented = true
                            }.buttonStyle(.borderless)
                            Button(signerTitle: "移除本机组件配置", role: .destructive) { removal = group; confirmRemoval = true }.buttonStyle(.borderless)
                        }.font(.subheadline)
                    }.padding(.vertical, 5)
                }
            }
            Section { Text("描述文件展示的是 CMS 声明字段，证书私钥在签名时重新验证；并非 Apple 信任链或设备安装结果证明。证书、密码和描述文件不上传服务器。") .font(.footnote).foregroundStyle(.secondary) }
            if let message { Section { Text(message).foregroundStyle(.orange).font(.caption) } }
        }.listStyle(.insetGrouped).navigationTitle("证书").searchable(text: $search, prompt: "证书摘要、Team 或 Bundle ID")
            .toolbar { ToolbarItem(placement: .navigationBarTrailing) { Button { importPresented = true } label: { SignerActionLabel(title: "导入", systemImage: "square.and.arrow.down") } } }
            .sheet(isPresented: $importPresented, onDismiss: refresh) { NavigationStack { LocalCertificateImportView() } }
            .onAppear(perform: refresh).refreshable { refresh() }
            .sheet(isPresented: $editPresented) {
                NavigationStack {
                    Form {
                        TextField("配置名称（留空使用 Bundle ID）", text: $editName)
                        Toggle("收藏", isOn: $editFavorite)
                        Text("仅修改显示名称和收藏，不改变组件 ID、证书或授权。") .font(.caption).foregroundStyle(.secondary)
                    }.navigationTitle("编辑配置").toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("取消") { editPresented = false; editing = nil } }
                        ToolbarItem(placement: .confirmationAction) { Button("保存") { savePresentation() }.disabled(LocalProfilePresentation.make(name: editName, favorite: editFavorite) == nil) }
                    }
                }
            }
            .confirmationDialog("移除所选本机配置？", isPresented: $confirmRemoval) {
                Button("确认移除", role: .destructive) { removeApproved() }
                Button("取消", role: .cancel) { removal = nil }
            } message: { Text("仅移除所选本机描述文件组；不吊销 Apple 授权、不删除 P12、IPA 或历史记录。") }
    }
    private func savePresentation() {
        guard let approved = editing, let value = LocalProfilePresentation.make(name: editName, favorite: editFavorite) else { return }
        editPresented = false; editing = nil
        do { try LocalProfileLibrary.updatePresentation(approved, value: value); refresh() }
        catch { message = "配置已变化或不可读，未修改名称；请刷新。" }
    }
    private func removeApproved() {
        guard let approved = removal else { return }
        removal = nil
        do {
            let original = try LocalProfileLibrary.load(ids: approved.ids)
            guard !original.isEmpty, LocalProfileLibrary.profileDigests(original) == approved.profileSHA256 else { throw LocalProfileMetadata.Failure.invalid }
            try LocalProfileLibrary.remove(ids: approved.ids); refresh()
        } catch { message = "配置已变化或无法读取，未移除；请刷新后重试。" }
    }
    private func refresh() {
        do { certificates = try LocalP12Library.entries(); profiles = try LocalProfileLibrary.summaries(); message = nil }
        catch { message = "部分证书库或描述文件摘要无法读取，原始记录未删除。" }
    }
}

@MainActor private struct LocalCertificateImportView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var p12: URL?
    @State private var password = ""
    @State private var profiles: [LocalProfileMetadata] = []
    @State private var choosingProfiles = false
    @State private var importing = false
    @State private var replacing = false
    @State private var approvedChange: LocalProfileLibrary.ChangeApproval?
    @State private var finished = false
    @State private var message: String?
    private var ids: [String] { profiles.map { String($0.appID.dropFirst($0.team.count + 1)) }.sorted() }
    private var plan: LocalProfilePlan { .evaluate(ids: ids, profiles: profiles, requireExactSelection: true) }
    private var step: Int { finished ? 3 : p12 == nil ? 1 : profiles.isEmpty ? 2 : 3 }
    var body: some View {
        List {
            Section {
                HStack(spacing: 8) {
                    stepView(1, "P12", "key.fill")
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                    stepView(2, "描述文件", "doc.text.fill")
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                    stepView(3, "导入", "checkmark.seal.fill")
                }.padding(.vertical, 14)
            }
            Section("1 · 证书") {
                Button { choosingProfiles = false; importing = true } label: { SignerSettingsRow(title: p12?.lastPathComponent ?? "选择 P12 / PFX", symbol: "doc.badge.plus") }.buttonStyle(.plain)
                SecureField("P12 密码（可为空）", text: $password).textContentType(.password)
            }.disabled(finished)
            Section("2 · 主程序及扩展") {
                Button { choosingProfiles = true; importing = true } label: { SignerSettingsRow(title: "选择描述文件", symbol: "doc.on.doc.fill", value: "\(profiles.count) 份") }.buttonStyle(.plain)
                ForEach(Array(profiles.enumerated()), id: \.offset) { item in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.element.appID).font(.subheadline).textSelection(.enabled)
                        Text(item.element.expires.formatted(date: .abbreviated, time: .omitted)).font(.caption).foregroundStyle(.secondary)
                        Button(signerTitle: "移除选择", role: .destructive) { profiles.remove(at: item.offset) }.font(.caption).buttonStyle(.borderless)
                    }
                }
                if !profiles.isEmpty { ForEach(plan.findings, id: \.self) { Text($0).font(.caption).foregroundStyle(.orange) } }
            }.disabled(finished)
            Section("3 · 保存") {
                if let message { Text(message).font(.footnote).foregroundStyle(finished ? Color.green : Color.orange) }
                if !finished {
                    Button(action: prepareImport) { SignerActionLabel(title: "验证并导入", systemImage: "checkmark.shield").frame(maxWidth: .infinity) }
                        .buttonStyle(.borderedProminent).disabled(p12 == nil || !plan.completeMetadata)
                }
                Text("仅保留原加密 P12 和精确组件 Profile；不会保存密码，不会自动申请、修改或吊销 Apple 授权。") .font(.caption).foregroundStyle(.secondary)
            }
        }.listStyle(.insetGrouped).navigationTitle("导入证书").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button(signerTitle: finished ? "完成" : "取消") { dismiss() } } }
            .fileImporter(isPresented: $importing, allowedContentTypes: choosingProfiles ? [UTType(filenameExtension: "mobileprovision") ?? .data] : [UTType(filenameExtension: "p12") ?? .data, UTType(filenameExtension: "pfx") ?? .data], allowsMultipleSelection: choosingProfiles) { result in
                do {
                    let urls = try result.get()
                    if choosingProfiles {
                        guard urls.count <= 32 else { throw LocalProfileMetadata.Failure.invalid }
                        let chosen = try urls.map(LocalProfileMetadata.read)
                        guard Set(chosen.map(\.appID)).count == chosen.count else { throw LocalProfileMetadata.Failure.invalid }
                        // User explicitly selects a replacement collection; do not mutate stored profiles yet.
                        profiles = chosen
                    } else {
                        guard let file = urls.first, urls.count == 1, ["p12", "pfx"].contains(file.pathExtension.lowercased()) else { throw LocalSigningIdentity.Failure.invalidFile }
                        p12 = file; password = ""
                    }
                    message = nil
                } catch { message = error.localizedDescription }
            }
            .confirmationDialog("替换此组件配置？", isPresented: $replacing, titleVisibility: .visible) {
                Button("确认导入并更新配置") { commit() }; Button("取消", role: .cancel) { approvedChange = nil }
            } message: { Text("相同组件 ID 已有保存记录。更新前请保留原描述文件；原加密 P12、签名与安装历史不会删除。") }
            .onChange(of: phase) { if $0 != .active { password = ""; approvedChange = nil; replacing = false } }
            .onDisappear { password = ""; approvedChange = nil }
    }
    private func stepView(_ number: Int, _ title: String, _ symbol: String) -> some View {
        VStack(spacing: 6) {
            SignerIcon(symbol: number < step || finished ? "checkmark" : symbol, color: number <= step ? Color.accentColor : Color.secondary, size: 38)
            Text(title).font(.caption).foregroundStyle(number <= step ? Color.primary : Color.secondary)
        }.frame(maxWidth: .infinity)
    }
    private func prepareImport() {
        guard phase == .active, p12 != nil, plan.completeMetadata else { return }
        do {
            let change = try LocalProfileLibrary.ChangeApproval(ids: ids, proposed: profiles)
            approvedChange = change
            if !change.stored.isEmpty { replacing = true }
            else { commit() }
        } catch { message = "已有配置无法读取，未覆盖。" }
    }
    private func commit() {
        defer { self.approvedChange = nil; password = "" }
        guard phase == .active, let p12, plan.completeMetadata, let approvedChange,
              (try? LocalProfileLibrary.ChangeApproval(ids: ids, proposed: profiles)) == approvedChange else {
            message = "配置已变化或不可读，未导入，请重新核对。"
            return
        }
        let secret = password; password = ""
        do {
            _ = try LocalP12Library.archiveAndLoad(p12, password: secret, authorizedCertificates: plan.commonCertificateHashes)
            do {
                if approvedChange.stored != approvedChange.proposed {
                    try LocalProfileLibrary.save(ids: ids, profiles: profiles)
                }
                finished = true; message = "加密 P12 和 \(profiles.count) 份描述文件已保存。可在匹配的 IPA 签名页使用。"
            } catch { message = "加密 P12 已保存，描述文件保存未确认；请重新检查。" }
        } catch { message = error.localizedDescription }
    }
}
