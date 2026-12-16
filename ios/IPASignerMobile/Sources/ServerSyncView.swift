import Foundation
import SwiftUI

enum ServerArtifactKind: String, CaseIterable, Identifiable {
    case original, signed, external
    var id: String { rawValue }
    var symbol: String {
        switch self { case .original: return "app.dashed"; case .signed: return "checkmark.shield"; case .external: return "tray.and.arrow.down" }
    }
    var label: String { switch self { case .original: return "原始 IPA"; case .signed: return "签名 IPA"; case .external: return "外部 IPA" } }
    var vaultClassification: String {
        switch self { case .original: return "server-original"; case .signed: return "server-signed"; case .external: return "server-external-signed" }
    }
}
enum ServerSyncPolicy {
    static func validID(_ s: String) -> Bool { s.range(of: "^[0-9a-f]{32}$", options: .regularExpression) != nil }
    static func classificationLabel(_ s: String) -> String {
        switch s {
        case "server-external-signed": return "服务器外部 IPA（未验签）"
        case "server-signed": return "服务器签名产物（安装未验证）"
        case "server-original": return "服务器原始 IPA"
        case "user-original": return "用户导入原始 IPA"
        case "local-experimental-signed": return "本地实验签名 IPA（未验证）"
        case "user-signed": return "用户标记签名 IPA（未验签）"
        default: return "未分类 IPA"
        }
    }
}
enum ServerSetting: Decodable, Equatable {
    case text(String), boolean(Bool)
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let b = try? c.decode(Bool.self) { self = .boolean(b) }
        else { self = .text(try c.decode(String.self)) }
    }
    var label: String { switch self { case .text(let v): return v.isEmpty ? "保留原值" : v; case .boolean(let v): return v ? "开启" : "关闭" } }
}
struct ServerExtensionProfile: Decodable, Identifiable, Equatable {
    let id: String; let application_identifier: String; let bundle_pattern: String
    let expiration: String?; let device_count: Int?
    let created_at: String?
}
struct ServerProfileSummary: Decodable, Identifiable, Equatable {
    let id: String; let name: String; let bundle_pattern: String; let team_id: String; let profile_type: String
    let extensions: [ServerExtensionProfile]
    let expiration: String?; let device_count: Int?
    let updated_at: String?
    var reviewLabel: String { name + " · " + team_id + " · " + id }
}
struct ServerExtensionBinding: Decodable {
    let app_id: String; let profile_id: String; let extension_bundle_id: String; let extension_profile_id: String
}
struct ServerPluginBinding: Decodable { let bundle_id: String; let plugin_id: String; let name: String }
struct ServerSyncUnchanged: Decodable {
    let schema: Int; let authority: String; let revision: String; let unchanged: Bool
}
enum ProfileExpiryLabel {
    static func label(_ value: String?, now: Date = Date()) -> String {
        guard let value else { return "到期未知" }
        let parser = ISO8601DateFormatter()
        let normalized = value.range(of: "(Z|[+-][0-9]{2}:[0-9]{2})$", options: .regularExpression) == nil ? value + "Z" : value
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let fractional = parser.date(from: normalized)
        parser.formatOptions = [.withInternetDateTime]
        guard let date = fractional ?? parser.date(from: normalized) else { return "到期未知" }
        let remaining = date.timeIntervalSince(now)
        if remaining <= 0 { return "已过期" }
        let days = Int(ceil(remaining / 86400))
        return days <= 30 ? "剩余 \(days) 天（近期到期）" : "剩余 \(days) 天"
    }
}
struct ServerSyncConfiguration: Decodable {
    let revision: String?
    let schema: Int; let authority: String; let settings: [String: ServerSetting]; let profiles: [ServerProfileSummary]
    let extension_bindings: [ServerExtensionBinding]; let plugin_bindings: [ServerPluginBinding]
}
struct ServerComponentMapping: Decodable, Equatable { let source: String; let target: String }
struct ServerSigningPlan: Decodable {
    let component_mappings: [ServerComponentMapping]?
    var capabilities: [String:Bool]? = nil
    let app_id: String; let source_bundle_id: String; let source_extensions: [String]; let family: String
    let options: [String: ServerSetting]; let target_bundle_id: String; let profile: ServerProfileSummary?
    let state: String; let authorization: String
}

// Compare only the reviewed app/configuration. Unrelated profile or plugin edits
// must not invalidate a review. These summaries are not proof of authorization.
struct ServerSigningReview {
    let plan: ServerSigningPlan
    let profile: ServerProfileSummary
    let bindings: [String: String]

    func matches(_ fresh: ServerSigningPlan, configuration: ServerSyncConfiguration? = nil) -> Bool {
        guard fresh.app_id == plan.app_id, fresh.source_bundle_id == plan.source_bundle_id,
              fresh.target_bundle_id == plan.target_bundle_id, fresh.family == plan.family,
              fresh.source_extensions == plan.source_extensions, fresh.component_mappings == plan.component_mappings,
              fresh.options == plan.options, fresh.capabilities == plan.capabilities else { return false }
        if plan.family != "manual" { return fresh.state == "AUTO_PROFILE_SELECTED" && fresh.profile == profile }
        guard fresh.state == "WEB_MANUAL", let configuration else { return false }
        return configuration.savedBindings(for: plan, profile: profile) == bindings
    }
}

extension ServerSyncConfiguration {
    func savedBindings(for plan: ServerSigningPlan, profile: ServerProfileSummary) -> [String: String]? {
        let components = Set(plan.source_extensions)
        let available = Set(profile.extensions.map(\.id))
        guard profiles.filter({ $0.id == profile.id }) == [profile],
              components.count == plan.source_extensions.count, available.count == profile.extensions.count else { return nil }
        var result: [String: String] = [:]
        for row in extension_bindings where row.app_id == plan.app_id && row.profile_id == profile.id {
            guard components.contains(row.extension_bundle_id), available.contains(row.extension_profile_id),
                  result[row.extension_bundle_id] == nil else { return nil }
            result[row.extension_bundle_id] = row.extension_profile_id
        }
        return result
    }
}
struct ServerSignReceipt: Decodable { let id: String; let app_id: String; let profile_id: String; let status: String }
struct ServerLibraryItem: Decodable, Identifiable {
    let id: String; let title: String; let bundle_id: String; let version: String
    var original_name: String? = nil
    var size_bytes: Int64? = nil
    var file_state: String? = nil
    var created_at: String? = nil
    var fileSummary: String {
        [original_name, created_at, size_bytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }, file_state.map { OriginalFileState.label($0) }]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}
struct ServerLibraryPage: Decodable {
    let kind: String; let items: [ServerLibraryItem]; let next_cursor: String?
    var filtered: Bool? = nil
}

private enum ServerBatchPresentation: Identifiable {
    case signing(ServerBatchSelection), download(ServerDownloadSelection), install(ServerDownloadSelection)
    var id: UUID { switch self { case .signing(let value): return value.id; case .download(let value): return value.id; case .install(let value): return value.id } }
}

struct ServerSyncView: View {
    @ObservedObject var client: MobileAPIClient
    @ObservedObject var vault: DocumentVault
    @ObservedObject var portal: PortalController
    @State private var configuration: ServerSyncConfiguration?
    @State private var kind = ServerArtifactKind.original
    @State private var items: [ServerLibraryItem] = []
    @State private var cursor: String?
    @State private var busy = false
    @State private var message: String?
    @State private var search = ""
    @State private var activeSearch = ""
    @State private var filterDays = 0
    @State private var filterSize = ServerLibrarySize.all
    @State private var activeFilter: ServerLibraryFilter?
    private var supportsFilters: Bool { client.apiContract?.supports("library_filters_v1") == true }
    @State private var loadedLibraryRevision: UUID?
    @State private var selected = Set<String>()
    @State private var batchMode = false
    @State private var confirmClearTransfers = false
    @State private var deleteSelection: ServerBatchDeleteSelection?
    @State private var batchPresentation: ServerBatchPresentation?
    @State private var loadedEpoch: UUID?
    private var currentSession: Bool { loadedEpoch == client.signingSessionEpoch && client.catalog != nil }
    @Environment(\.scenePhase) private var phase
    private let directBatch: Bool
    init(client: MobileAPIClient, vault: DocumentVault, portal: PortalController,
         initialKind: ServerArtifactKind = .original, startBatch: Bool = false) {
        self.client = client; self.vault = vault; self.portal = portal
        _kind = State(initialValue: initialKind); _batchMode = State(initialValue: startBatch)
        directBatch = startBatch
    }
    var body: some View {
        List {
            overviewSection
            if directBatch { librarySection }
            shortcutsSection
            if currentSession, let configuration {
                profileSection(configuration)
                bindingSection(configuration)
            }
            if !directBatch { librarySection }
            cacheSection
        }.navigationTitle("应用库").searchable(text: $search, prompt: "搜索应用、Bundle ID 或版本")
        .confirmationDialog("仅清理分段下载缓存，不删除已导入 IPA？", isPresented: $confirmClearTransfers, titleVisibility: .visible) {
            Button("清理下载缓存", role: .destructive) { do { try client.clearPartialDownloads(); message = "下载缓存已清理。" } catch { message = error.localizedDescription } }
        }
        .sheet(item: $batchPresentation, onDismiss: { selected.removeAll() }) { presentation in
            switch presentation {
            case .signing(let selection): ServerBatchSigningView(selection: selection, client: client, vault: vault)
            case .download(let selection): ServerBatchDownloadView(selection: selection, client: client, vault: vault)
            case .install(let selection): ServerBatchInstallReview(selection:selection,client:client,vault:vault)
            }
        }
        .sheet(item: $deleteSelection, onDismiss: { selected.removeAll(); Task { await reload() } }) { selection in
            ServerBatchDeleteView(selection: selection, client: client)
        }
        .task { await reload() }
        .onAppear { if currentSession { Task { await reload() } } }
        .refreshable { await reload() }
        .onSubmit(of: .search) { Task { await reload() } }
        .onChange(of: kind) { _ in Task { await reload() } }
        .onChange(of: filterDays) { _ in Task { await reload() } }
        .onChange(of: filterSize) { _ in Task { await reload() } }
        .onChange(of: phase) { value in if value == .active { Task { await reload() } } }
        .onChange(of: batchMode) { _ in selected.removeAll() }
        .onChange(of: client.libraryRevision) { _ in Task { await reload() } }
        .onChange(of: client.signingSessionEpoch) { _ in
            configuration = nil; items = []; selected = []; cursor = nil; loadedEpoch = nil
            message = nil; batchPresentation = nil; deleteSelection = nil; batchMode = false
            filterDays = 0; filterSize = .all; activeFilter = nil
            if !busy { Task { await reload() } }
        }
        .onChange(of: busy) { value in
            if !value && (!currentSession || loadedLibraryRevision != client.libraryRevision) && client.catalog != nil { Task { await reload() } }
        }
    }
    private var profileCountLabel: String {
        guard currentSession, let configuration else { return "—" }
        return String(configuration.profiles.count)
    }
    private var libraryCountLabel: String { currentSession ? String(items.count) : "—" }
    private var extensionCountLabel: String {
        guard currentSession, let configuration else { return "—" }
        let count: Int = configuration.profiles.reduce(0) { total, profile in total + profile.extensions.count }
        return String(count)
    }

    @ViewBuilder
    private var overviewSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 16) {
                Label("SERVER LIBRARY", systemImage: "server.rack").font(.caption.weight(.semibold)).tracking(1.5)
                Text("应用与签名配置").font(.title2.bold())
                HStack(spacing: 12) {
                    overviewMetric("签名配置", value: profileCountLabel)
                    overviewMetric("当前列表", value: libraryCountLabel)
                    overviewMetric("扩展授权", value: extensionCountLabel)
                }
                Text("签名配置由服务器统一管理，证书私钥不会下载至手机。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .foregroundStyle(.primary).padding(20).frame(maxWidth: .infinity, alignment: .leading)
            .signerHero()
            .listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 8, trailing: 0)).listRowBackground(Color.clear)
        }
    }

    @ViewBuilder
    private var shortcutsSection: some View {
        Section("快捷操作") {
            NavigationLink { ServerConfigurationView(client: client, replaces: nil, sourceEpoch: client.signingSessionEpoch) } label: { SignerActionLabel(title: "新增签名配置", systemImage: "plus.rectangle.on.rectangle") }.disabled(busy || !currentSession)
            NavigationLink { ServerActivityView(client: client, vault: vault, sourceEpoch: client.signingSessionEpoch) } label: { SignerActionLabel(title: "全局签名活动", systemImage: "clock.arrow.circlepath") }.disabled(busy || !currentSession)
            NavigationLink { ServerAuditView(client: client, sourceEpoch: client.signingSessionEpoch) } label: { SignerActionLabel(title: "操作审计", systemImage: "list.bullet.rectangle") }.disabled(busy || !currentSession)
            NavigationLink { ServerBatchRenewalView(client: client, sourceEpoch: client.signingSessionEpoch) } label: { SignerActionLabel(title: "批量续签计划", systemImage: "arrow.triangle.2.circlepath") }.disabled(busy || !currentSession)
            NavigationLink { ServerStorageView(client: client, vault: vault, sourceEpoch: client.signingSessionEpoch) } label: { SignerActionLabel(title: "存储与重复文件", icon: "ActionFolder") }.disabled(busy || !currentSession)
            Button { Task { await reload() } } label: { SignerActionLabel(title: "刷新配置与应用库", icon: "ActionRefresh") }.disabled(busy)
            if busy { ProgressView("正在处理服务器请求…").font(.footnote) }
            if let message { Text(message).font(.footnote).foregroundStyle(.secondary) }
        }
    }

    @ViewBuilder
    private func profileSection(_ configuration: ServerSyncConfiguration) -> some View {
        Section("签名配置 · \(configuration.profiles.count)") {
            if configuration.profiles.isEmpty {
                Label("暂无签名配置", systemImage: "creditcard").foregroundStyle(.secondary)
            }
            if client.apiContract?.supports("profile_batch_review_v1") == true && !configuration.profiles.isEmpty {
                NavigationLink { ServerBatchProfileMaintenanceView(profiles: configuration.profiles, client: client, sourceEpoch: client.signingSessionEpoch) } label: { SignerActionLabel(title: "批量更新描述文件", systemImage: "arrow.triangle.2.circlepath") }.disabled(busy || !currentSession)
            }
            ForEach(configuration.profiles) { p in
                DisclosureGroup {
                    if let expiration = p.expiration { LabeledContent("到期时间", value: expiration).font(.caption) }
                    if let count = p.device_count { LabeledContent("授权设备", value: String(count)) }
                    if !p.extensions.isEmpty {
                        Text("扩展描述文件").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        ForEach(p.extensions) { e in
                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: "puzzlepiece.extension").foregroundStyle(Color.accentColor)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(e.application_identifier).font(.caption)
                                    Text(ProfileExpiryLabel.label(e.expiration)).font(.caption2).foregroundStyle(.secondary)
                                }
                            }.padding(.vertical, 4)
                        }
                    }
                    NavigationLink { ServerProfileMaintenanceView(profile: p, client: client, sourceEpoch: client.signingSessionEpoch) } label: { SignerActionLabel(title: "更新主 / 扩展描述文件", systemImage: "arrow.triangle.2.circlepath") }.disabled(busy)
                    NavigationLink { ServerConfigurationView(client: client, replaces: p, sourceEpoch: client.signingSessionEpoch) } label: { SignerActionLabel(title: "创建替代证书配置", systemImage: "creditcard.fill") }.disabled(busy)
                } label: { profileLabel(p) }
            }
        }
    }

    @ViewBuilder
    private func bindingSection(_ configuration: ServerSyncConfiguration) -> some View {
        Section("绑定与高级设置") {
            DisclosureGroup("扩展绑定（\(configuration.extension_bindings.count)）") {
                ForEach(Array(configuration.extension_bindings.enumerated()), id: \.offset) { row in
                    VStack(alignment: .leading) {
                        Text(row.element.extension_bundle_id).font(.caption)
                        Text("配置 " + String(row.element.profile_id.prefix(8)) + " · 扩展 " + String(row.element.extension_profile_id.prefix(8))).font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
            DisclosureGroup("应用插件绑定（\(configuration.plugin_bindings.count)）") {
                ForEach(Array(configuration.plugin_bindings.enumerated()), id: \.offset) { row in
                    VStack(alignment: .leading) { Text(row.element.name); Text(row.element.bundle_id).font(.caption).foregroundStyle(.secondary) }
                }
            }
            DisclosureGroup("服务器高级参数") {
                ForEach(configuration.settings.keys.sorted(), id: \.self) { key in
                    LabeledContent(key, value: configuration.settings[key]?.label ?? "")
                }
            }
            if let revision = configuration.revision { Text("配置版本 " + String(revision.prefix(12))).font(.caption2).foregroundStyle(.secondary) }
        }
    }

    @ViewBuilder
    private var librarySection: some View {
        Section("应用库") {
            Picker("类型", selection: $kind) { ForEach(ServerArtifactKind.allCases) { k in Text(k.label).tag(k) } }.pickerStyle(.segmented).disabled(busy)
            if supportsFilters {
                Picker("创建时间",selection:$filterDays) { Text("不限").tag(0);Text("近 7 天").tag(7);Text("近 30 天").tag(30);Text("近 90 天").tag(90) }.disabled(busy)
                Picker("文件大小",selection:$filterSize) { ForEach(ServerLibrarySize.allCases) { Text($0.title).tag($0) } }.disabled(busy)
                if filterDays != 0 || filterSize != .all { Text("按服务端实际文件大小和记录创建时间筛选；更改筛选会清空批量选择。") .font(.caption).foregroundStyle(.secondary) }
            }
            Toggle("批量选择 · 最多 10 项", isOn: $batchMode).disabled(busy || !currentSession)
            if batchMode {
                Button { selected.removeAll() } label: { SignerActionLabel(title: "清空已选（包括隐藏项）", systemImage: "xmark.circle") }.disabled(busy || selected.isEmpty)
                Button { openBatchDownload() } label: { SignerActionLabel(title: "下载所选 \(selected.count) 项", systemImage: "arrow.down.to.line") }.disabled(busy || !currentSession || selected.isEmpty)
                Button(role: .destructive) { openBatchDelete() } label: { SignerActionLabel(title: "审核并删除所选 \(selected.count) 项", icon: "ActionDelete") }.disabled(busy || !currentSession || selected.isEmpty)
                if kind == .signed {
                    Button { openBatchInstall() } label: { SignerActionLabel(title:"审核所选安装版本",systemImage:"arrow.down.app") }.disabled(busy || !currentSession || selected.isEmpty)
                }
                if kind == .original {
                    Button { openBatchReview() } label: { SignerActionLabel(title: "审核并批量签名", systemImage: "checkmark.shield") }.disabled(busy || !currentSession || selected.isEmpty)
                }
            }
            if currentSession && items.isEmpty && !busy {
                VStack(alignment: .leading, spacing: 5) {
                    Label("没有匹配的 IPA", systemImage: "shippingbox").font(.subheadline.weight(.medium))
                    Text(cursor != nil ? "本页无匹配项，仍有后续记录可继续加载。" : "请调整筛选、搜索词或刷新应用库。").font(.caption).foregroundStyle(.secondary)
                }.padding(.vertical, 8)
            }
            libraryRows
            if currentSession && cursor != nil { Button { Task { await loadMore() } } label: { SignerActionLabel(title: "加载更多版本", systemImage: "ellipsis.circle") }.disabled(busy) }
        }
    }

    @ViewBuilder
    private var libraryRows: some View {
        ForEach(currentSession ? items : []) { item in
            if batchMode {
                Button {
                    if selected.contains(item.id) { selected.remove(item.id) }
                    else if selected.count < 10 { selected.insert(item.id) }
                } label: {
                    HStack { SignerGlyph(icon: selected.contains(item.id) ? "ActionCheck" : "ActionUnselected"); itemLabel(item) }
                }.disabled(busy)
            } else {
                NavigationLink { ServerArtifactDetail(item: item, kind: kind, client: client, vault: vault, sourceEpoch: client.signingSessionEpoch) } label: { itemLabel(item) }.disabled(busy || !currentSession)
            }
        }
    }

    @ViewBuilder
    private var cacheSection: some View {
        Section("本地缓存") {
            Button(role: .destructive) { confirmClearTransfers = true } label: { SignerActionLabel(title: "清理未完成的下载缓存", icon: "ActionDelete") }.disabled(busy)
        }
    }
    private func overviewMetric(_ label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(value).font(.title2.weight(.semibold)).monospacedDigit()
            Text(label).font(.caption2).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, alignment: .leading).padding(10)
            .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
    }
    private func profileLabel(_ p: ServerProfileSummary) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "checkmark.shield").font(.title3.weight(.medium)).foregroundStyle(Color.accentColor)
                .frame(width: 40, height: 40).background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
            VStack(alignment: .leading, spacing: 5) {
                Text(p.reviewLabel).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                Text(p.bundle_pattern).font(.caption).foregroundStyle(.secondary)
                Text(ProfileExpiryLabel.label(p.expiration) + " · \(p.extensions.count) 个扩展").font(.caption2).foregroundStyle(.secondary)
            }
        }.padding(.vertical, 5)
    }
    private func itemLabel(_ item: ServerLibraryItem) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: kind.symbol).font(.title3.weight(.medium))
                .foregroundStyle(Color.accentColor).frame(width: 42, height: 42)
                .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 11))
            VStack(alignment: .leading, spacing: 5) {
                Text(item.title).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                Text(item.bundle_id).font(.caption).foregroundStyle(.secondary)
                Text(item.version.isEmpty ? "版本未知" : "v" + item.version).font(.caption2.weight(.medium)).foregroundStyle(.secondary)
                if !item.fileSummary.isEmpty { Text(item.fileSummary).font(.caption2).foregroundStyle(.secondary).lineLimit(2) }
            }
            Spacer(minLength: 0)
        }.padding(.vertical, 5)
    }
    @MainActor private func reload() async {
        guard !busy else { return }; busy = true; defer { busy = false }
        items = []; cursor = nil; message = nil; selected.removeAll()
        let requestedKind = kind, epoch = client.signingSessionEpoch, query = search
        let filter = supportsFilters ? ServerLibraryFilter.since(days:filterDays,size:filterSize) : nil
        loadedEpoch = epoch; activeSearch = query; activeFilter = filter; loadedLibraryRevision = client.libraryRevision
        do {
            let config = try await client.syncConfiguration()
            guard epoch == client.signingSessionEpoch else { return }
            configuration = config
            let p = try await client.syncLibrary(kind: requestedKind, search: query, filter: filter)
            guard epoch == client.signingSessionEpoch, kind == requestedKind else { return }
            items = p.items; cursor = p.next_cursor
        } catch {
            guard epoch == client.signingSessionEpoch else { return }
            configuration = nil; message = error.localizedDescription
        }
    }
    @MainActor private func loadMore() async {
        guard !busy, currentSession, let cursor else { return }; busy = true; defer { busy = false }
        let epoch = client.signingSessionEpoch, requestedKind = kind, query = activeSearch
        do {
            let p = try await client.syncLibrary(kind: requestedKind, after: cursor, search: query, filter: activeFilter)
            guard epoch == client.signingSessionEpoch, kind == requestedKind, activeSearch == query else { return }
            let known = Set(items.map(\.id)); items += p.items.filter { !known.contains($0.id) }; self.cursor = p.next_cursor
        } catch { if epoch == client.signingSessionEpoch { message = error.localizedDescription } }
    }
    private func openBatchReview() {
        guard !busy, currentSession, kind == .original else { return }
        let chosen = items.filter { selected.contains($0.id) }
        guard chosen.count == selected.count, ServerBatchSigningPolicy.validSelection(chosen.map(\.id)) else {
            selected.removeAll(); message = "应用清单已变化，请重新选择。"; return
        }
        batchPresentation = .signing(ServerBatchSelection(items: chosen, epoch: client.signingSessionEpoch))
    }

    private func openBatchDelete() {
        guard !busy, currentSession else { return }
        let chosen = items.filter { selected.contains($0.id) }
        guard chosen.count == selected.count, ServerBatchSigningPolicy.validSelection(chosen.map(\.id)) else { message = "选择已变化，请重新选择。"; return }
        deleteSelection = ServerBatchDeleteSelection(items: chosen, kind: kind, epoch: client.signingSessionEpoch)
    }

    private func openBatchInstall() {
        guard !busy,currentSession,kind == .signed else { return }
        let chosen = items.filter { selected.contains($0.id) }
        guard chosen.count == selected.count, ServerBatchSigningPolicy.validSelection(chosen.map(\.id)) else { message = "选择已变化，请重新选择。"; return }
        batchPresentation = .install(ServerDownloadSelection(items:chosen,kind:.signed,epoch:client.signingSessionEpoch))
    }

    private func openBatchDownload() {
        guard !busy, currentSession else { return }
        let chosen = items.filter { selected.contains($0.id) }
        guard chosen.count == selected.count, ServerBatchSigningPolicy.validSelection(chosen.map(\.id)) else {
            selected.removeAll(); message = "应用清单已变化，请重新选择。"; return
        }
        batchPresentation = .download(ServerDownloadSelection(items: chosen, kind: kind, epoch: client.signingSessionEpoch))
    }

}
struct ServerArtifactDetail: View {
    let item: ServerLibraryItem; let kind: ServerArtifactKind
    @ObservedObject var client: MobileAPIClient
    @ObservedObject var vault: DocumentVault
    let sourceEpoch: UUID
    private var currentSession: Bool { sourceEpoch == client.signingSessionEpoch && client.catalog != nil }
    @State private var originalMetadata: OriginalFileState?
    private var originalAvailable: Bool { kind == .original && ServerOriginalActions.canSign(state: originalMetadata?.state) }
    private var canRetrieve: Bool { kind != .original || originalAvailable }
    @State private var plan: ServerSigningPlan?
    @State private var receipt: ServerSignReceipt?
    @State private var jobDetail: MobileJobDetail?
    @State private var tracked: [ServerJobRecord] = []
    @State private var unknownToAbandon: ServerJobRecord?
    @State private var confirmAbandon = false
    @State private var renewal: ServerRenewalPlan?
    @State private var renewalDue = Date().addingTimeInterval(7 * 86400)
    @State private var confirmRenewal = false
    @State private var serverPlans: ServerRenewalList?
    @State private var serverDue = Date().addingTimeInterval(7 * 86400)
    @State private var confirmServerSchedule = false
    @State private var renewalProfiles: [ServerProfileSummary] = []
    @State private var renewalProfileID = ""
    @State private var message: String?
    @State private var busy = false
    @State private var downloadedSignedFile: LocalFileDeletionApproval?
    @State private var downloadedSignedJobID: String?
    private var downloadedSignedVaultFile: VaultFile? {
        guard currentSession, downloadedSignedJobID == receipt?.id, let receipt = downloadedSignedFile, receipt.unchanged else { return nil }
        return vault.files.first(where: { $0.url == receipt.url })
    }
    @State private var downloadedFile: LocalFileDeletionApproval?
    private var downloadedVaultFile: VaultFile? {
        guard let receipt = downloadedFile, receipt.unchanged else { return nil }
        return vault.files.first(where: { $0.url == receipt.url })
    }
    @Environment(\.dismiss) private var dismiss
    @State private var confirmDelete = false
    @State private var confirmExternalCopy = false
    @State private var copiedOriginal: ServerLibraryItem?
    var body: some View {
        List {
            if !currentSession { Label("服务器会话已切换，请返回应用库重新选择。", systemImage: "exclamationmark.circle").foregroundStyle(.secondary) } else {
            artifactSection
            signingSection
            if originalAvailable, plan?.family != "manual", plan?.state == "AUTO_PROFILE_SELECTED" {
                Section("续签检查计划") {
                    DatePicker("计划时间", selection: $renewalDue, in: Date()...Date().addingTimeInterval(366 * 86400))
                    Button(signerTitle: "保存续签计划") {
                        do { try client.setRenewalPlan(appID: item.id, due: renewalDue); reloadTracked() } catch { message = error.localizedDescription }
                    }.disabled(busy)
                    if let renewal {
                        Text(renewal.due.formatted(date: .abbreviated, time: .shortened) + (renewal.isDue() ? " · 已到期" : " · 待检查"))
                        Button(signerTitle: "核对授权并重新签名") { confirmRenewal = true }.disabled(busy || !renewal.isDue())
                        Button(signerTitle: "移除检查计划", role: .destructive) { do { try client.setRenewalPlan(appID: item.id, due: nil); reloadTracked() } catch { message = error.localizedDescription } }
                    }
                    Text("计划仅在打开 App 时显示；到期须确认并由服务器重新匹配授权，不自动获取新证书或后台安装。") .font(.caption)
                }
            }
            if originalAvailable, plan?.state == "AUTO_PROFILE_SELECTED" {
                Section("服务器自动续签（可选）") {
                    Button(signerTitle: "刷新服务器续签计划") { Task { await loadServerPlans() } }.disabled(busy)
                    if let serverPlans {
                        if serverPlans.enabled {
                            VStack(alignment: .leading, spacing: 12) {
                                Label("一次性重签", systemImage: "calendar.badge.clock").font(.headline)
                                Text("固定原始版本与指定签名配置，服务器按时执行。").font(.caption).foregroundStyle(.secondary)
                                Picker("签名配置", selection: $renewalProfileID) {
                                    Text("请选择").tag("")
                                    ForEach(renewalProfiles) { p in Text(p.reviewLabel + " · " + ProfileExpiryLabel.label(p.expiration)).tag(p.id) }
                                }
                                DatePicker("执行时间", selection: $serverDue, in: Date().addingTimeInterval(120)...Date().addingTimeInterval(365 * 86400))
                                Button { confirmServerSchedule = true } label: { SignerActionLabel(title: "创建重签计划", systemImage: "calendar.badge.plus").frame(maxWidth: .infinity) }
                                    .buttonStyle(.borderedProminent)
                                    .disabled(busy || renewalProfileID.isEmpty || serverPlans.plans.contains { ["scheduled", "dispatching", "unknown"].contains($0.state) })
                            }.padding(.vertical, 6)
                        } else { Text("服务器自动续签未启用；仍可使用本地提醒。") .font(.caption) }
                        ForEach(serverPlans.plans) { record in
                            VStack(alignment: .leading) {
                                Text(Date(timeIntervalSince1970: TimeInterval(record.due_at)).formatted(date: .abbreviated, time: .shortened))
                                HStack {
                                    Text(renewalStateTitle(record.state)).font(.caption.weight(.semibold))
                                        .padding(.horizontal, 9).padding(.vertical, 5)
                                        .background(Color.accentColor.opacity(0.12), in: Capsule())
                                    if let status = record.job_status { SigningStatusChip(status: status) }
                                }
                                Text("签名配置：" + (renewalProfiles.first { $0.id == record.profile_id }?.name ?? String(record.profile_id.prefix(12))))
                                    .font(.caption).foregroundStyle(.secondary)
                                if !record.reason.isEmpty { Text(record.reason).font(.caption2) }
                                if record.state == "scheduled" {
                                    if serverPlans.enabled {
                                        Button(signerTitle: "改期至上方时间") { Task { await rescheduleServerPlan(record.id) } }.disabled(busy)
                                    }
                                    Button(signerTitle: "取消计划", role: .destructive) { Task { await cancelServerPlan(record.id) } }.disabled(busy)
                                }
                                if record.job_status != nil { Button(signerTitle: "查询签名任务") { Task { await showServerPlanJob(record) } }.disabled(busy) }
                            }
                        }
                    }
                    Text("仅按固定原始版本和主配置重签一次。授权或配置不匹配时停止，不自动申请 Apple Profile 或安装。") .font(.caption)
                }
            }
            if kind == .original && !tracked.isEmpty {
                Section("本机提交记录") {
                    ForEach(tracked) { record in
                        VStack(alignment: .leading) {
                            Text(String(record.id.prefix(16)) + " · " + record.state).font(.caption)
                            Button(signerTitle: "查询原任务") { Task { await recover(record) } }.disabled(busy)
                            if record.state == "submission_unknown" {
                                Button(signerTitle: "标记为不再等待", role: .destructive) { unknownToAbandon = record; confirmAbandon = true }.disabled(busy)
                            }
                        }
                    }
                }
            }
            if let receipt {
                Section("服务器任务") {
                    LabeledContent("任务 ID", value: String(receipt.id.prefix(16)))
                    LabeledContent("状态", value: jobDetail?.status ?? receipt.status)
                    Button(signerTitle: "刷新任务状态") { Task { await refreshJob(receipt.id) } }.disabled(busy)
                    NavigationLink {
                        NativeJobDetailView(summary: JobDetailSummary(id: receipt.id, title: item.title, bundleId: nil, status: jobDetail?.status ?? receipt.status, createdAt: jobDetail?.createdAt, finishedAt: jobDetail?.finishedAt), client: client, vault: vault, sourceEpoch: sourceEpoch)
                    } label: { SignerActionLabel(title: "打开任务详情与恢复入口", icon: "ActionSearch") }
                    if let local = downloadedSignedVaultFile {
                        NavigationLink { ArchiveDetailView(file: local, vault: vault, client: client, expectedFile: downloadedSignedFile) } label: { SignerActionLabel(title: "打开签名产物详情", icon: "ActionFolder") }
                    } else if downloadedSignedFile != nil && downloadedSignedJobID == receipt.id { Text("此前下载的签名产物已移除或变化。") .font(.caption).foregroundStyle(.orange) }
                    if let jobDetail, jobDetail.status == "succeeded", jobDetail.artifactPresent {
                        Button(signerTitle: "手动复制签名 IPA 至单机库") { Task { await retrieveSigned(receipt.id) } }.disabled(busy)
                        ServerInstallButton(client: client, jobID: receipt.id, title: item.title,
                            version: nil, sourceEpoch: sourceEpoch, blocked: busy)
                    }
                    if let failure = jobDetail?.failureCode { Text(failure).font(.caption) }
                }
            }
            if let message { Text(message).font(.caption) }
            }
        }.navigationTitle(item.title).onAppear { vault.refresh() }.task { if currentSession && kind == .original { reloadTracked() } }
        .confirmationDialog("复制为新的原始 IPA？原外部文件保留，仍需重新签名及验证。", isPresented: $confirmExternalCopy, titleVisibility: .visible) {
            Button("确认转入原始库") { Task { await copyExternal() } }
        }
        .confirmationDialog("永久删除服务器上的此 IPA 文件？保留其他签名产物及历史记录；本机副本不受影响。", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("确认删除 IPA", role: .destructive) { Task { await removeArtifact() } }
        }
        .onChange(of: client.signingSessionEpoch) { _ in
            confirmDelete = false; confirmExternalCopy = false; copiedOriginal = nil; downloadedFile = nil
            plan = nil; originalMetadata = nil; receipt = nil; jobDetail = nil; downloadedSignedFile = nil; downloadedSignedJobID = nil; tracked = []; renewal = nil; serverPlans = nil
            confirmRenewal = false; confirmServerSchedule = false; confirmAbandon = false
            renewalProfiles = []; renewalProfileID = ""
        }
        .confirmationDialog("允许服务器在指定时间执行一次重签？无需 iPhone 在线。", isPresented: $confirmServerSchedule, titleVisibility: .visible) {
            Button("授权服务器重签") { Task { await createServerPlan() } }
        }
        .confirmationDialog("按当前服务器授权重新签名？", isPresented: $confirmRenewal, titleVisibility: .visible) {
            Button("确认续签") { Task { await executeRenewal() } }
        }
        .confirmationDialog("确认已经在服务器核对原任务？此操作不会取消服务器上的签名任务。", isPresented: $confirmAbandon, titleVisibility: .visible) {
            Button("不再等待", role: .destructive) {
                if currentSession, let record = unknownToAbandon { do { try client.abandonUnknown(record); reloadTracked() } catch { message = error.localizedDescription } }
            }
        }
    }
    @ViewBuilder private var artifactSection: some View {
            Section(kind.label) {
                LabeledContent("名称", value: item.title); LabeledContent("Bundle ID", value: item.bundle_id); LabeledContent("版本", value: item.version)
                if ServerSyncPolicy.validID(item.id) {
                    NavigationLink {
                        AnyView(ServerDownloadHistoryView(client: client, vault: vault, epoch: sourceEpoch, artifactKeys: [kind.rawValue + ":" + item.id]))
                    } label: { SignerActionLabel(title: "此文件的持久化下载回执", systemImage: "clock.arrow.circlepath") }
                }
                if kind == .external {
                    Text("外部导入未验签，不提供 OTA 安装。可复制至原始库重新签名。原外部文件保留。") .font(.caption)
                    Button { confirmExternalCopy = true } label: { SignerActionLabel(title: "转入原始库重新签名", icon: "ActionSign") }.disabled(busy)
                    if let copiedOriginal {
                        NavigationLink { ServerArtifactDetail(item: copiedOriginal, kind: .original, client: client, vault: vault, sourceEpoch: sourceEpoch) } label: { SignerActionLabel(title: "打开原始 IPA 签名设置", icon: "ActionSettings") }
                    }
                }
                if let fraction = client.transferFraction(kind: kind, id: item.id) { ProgressView(value: fraction) }
                Button { Task { await retrieve() } } label: { SignerActionLabel(title: "下载 IPA 至本机（支持续传）", icon: "ActionDownload") }.disabled(busy || !canRetrieve)
                Button(role: .destructive) { confirmDelete = true } label: { SignerActionLabel(title: "删除服务器 IPA 文件", icon: "ActionDelete") }.disabled(busy || (kind == .original && ServerOriginalActions.archiveAction(state: originalMetadata?.state) == nil))
                if let local = downloadedVaultFile {
                    LabeledContent("本机文件", value: local.name).font(.caption)
                    NavigationLink { ArchiveDetailView(file: local, vault: vault, client: client, expectedFile: downloadedFile) } label: { SignerActionLabel(title: "打开本机文件详情", icon: "ActionFolder") }
                    ShareLink(item: local.url) { Label("导出下载的 IPA", systemImage: "square.and.arrow.up") }
                } else if downloadedFile != nil {
                    Text("原下载文件已移除或发生变化；请重新下载核对。") .font(.caption).foregroundStyle(.orange)
                }
                if kind == .signed {
                    ServerInstallButton(client: client, jobID: item.id, title: item.title,
                        version: "v"+item.version, sourceEpoch: sourceEpoch, blocked: busy)
                }
            }
    }
    @ViewBuilder private var signingSection: some View {
            if kind == .original {
                OriginalArchiveControls(itemID: item.id, client: client, sourceEpoch: sourceEpoch, parentBusy: busy, onMetadata: originalStateChanged)
                Section("服务端签名") {
                    NavigationLink("版本与签名记录") { ServerVersionHistoryView(app: item, client: client, vault: vault, sourceEpoch: sourceEpoch) }
                    if !originalAvailable { Text("原件可用后才重新读取签名配置；归档原件请先恢复。") .font(.caption).foregroundStyle(.secondary) }
                    Button(signerTitle: "读取实际自动签名配置") { Task { await preview() } }.disabled(busy || !originalAvailable)
                    if originalAvailable, let plan {
                        LabeledContent("目标 ID", value: plan.target_bundle_id)
                        LabeledContent("规则", value: plan.family)
                        ForEach(plan.source_extensions, id: \.self) { Text($0).font(.caption) }
                        ForEach(plan.component_mappings ?? [], id: \.source) { m in Text(m.source + " → " + m.target).font(.caption2) }
                        if let profile = plan.profile {
                            LabeledContent("主配置", value: profile.reviewLabel)
                            ForEach(profile.extensions) { Text($0.application_identifier).font(.caption2) }
                            Text("显示主配置下已上传的扩展授权；实际扩展匹配和权限仍由 Web 签名引擎执行。") .font(.caption)
                        }
                        DisclosureGroup("本次高级参数") { ForEach(plan.options.keys.sorted(), id: \.self) { key in LabeledContent(key, value: plan.options[key]?.label ?? "") } }
                        NavigationLink("高级参数与扩展配置") {
                            ServerManualSigningView(item: item, plan: plan, client: client, sourceEpoch: sourceEpoch) { value in receipt = value; reloadTracked() }
                        }.disabled(busy)
                        if plan.state == "AUTO_PROFILE_SELECTED" {
                            Button(signerTitle: "提交服务器自动签名") { Task { await submit() } }.disabled(busy || receipt != nil)
                        } else { Text("可进入高级参数与扩展配置选择指定签名配置；缺少授权时需补齐描述文件。") .font(.caption) }
                    }
                }
            }
    }
    @MainActor private func originalStateChanged(_ value: OriginalFileState?) {
        guard currentSession, kind == .original else { return }
        originalMetadata = value
        // Any refresh or mutation invalidates the previous authorization preview.
        // Preserve actual task receipts and read-only history.
        plan = nil; serverPlans = nil; renewalProfiles = []; renewalProfileID = ""
        confirmRenewal = false; confirmServerSchedule = false; confirmDelete = false
        if originalAvailable {
            Task { await preview(); if originalAvailable && plan?.state == "AUTO_PROFILE_SELECTED" { await loadServerPlans() } }
        }
    }
    private func renewalStateTitle(_ state: String) -> String {
        switch state {
        case "scheduled": return "待执行"
        case "dispatching": return "正在提交"
        case "submitted": return "已入队"
        case "blocked": return "授权或配置不匹配"
        case "unknown": return "提交结果待核对"
        case "cancelled": return "已取消"
        default: return state
        }
    }
    @MainActor private func copyExternal() async {
        guard currentSession, !busy, kind == .external else { return }; busy = true; defer { busy = false }
        do { let value = try await client.externalToOriginal(id: item.id, expectedEpoch: sourceEpoch); guard currentSession else { return }; copiedOriginal = value; message = "已转入原始库，可重新签名。" }
        catch { message = "转入结果未确认，请刷新原始库核对。" }
    }
    @MainActor private func removeArtifact() async {
        guard currentSession, !busy, kind != .original || ServerOriginalActions.archiveAction(state: originalMetadata?.state) != nil else { return }; busy = true; defer { busy = false }
        do {
            try await client.deleteServerArtifact(kind: kind, id: item.id, expectedEpoch: sourceEpoch)
            guard currentSession else { return }; dismiss()
        } catch { message = "删除结果未确认，请刷新服务器文件库核对。" }
    }
    @MainActor private func loadServerPlans() async {
        guard currentSession, originalAvailable, !busy else { return }; busy = true; defer { busy = false }
        do {
            let records = try await client.serverRenewals(appID: item.id)
            guard currentSession else { return }
            serverPlans = records
            guard records.enabled, let plan else { return }
            let configuration = try await client.syncConfiguration()
            guard currentSession else { return }
            renewalProfiles = configuration.profiles.filter { $0.bundle_pattern == plan.target_bundle_id }
            if !renewalProfiles.contains(where: { $0.id == renewalProfileID }) {
                renewalProfileID = renewalProfiles.first(where: { $0.id == plan.profile?.id })?.id ?? ""
            }
        } catch { if currentSession { message = error.localizedDescription } }
    }
    @MainActor private func createServerPlan() async {
        guard currentSession, originalAvailable, !busy, let plan,
              let profile = renewalProfiles.first(where: { $0.id == renewalProfileID }) else { return }
        busy = true
        let selected = renewalProfileID
        let due = serverDue
        do {
            let verified = try await client.syncPlan(appID: item.id, profileID: selected, expectedEpoch: sourceEpoch)
            guard currentSession, originalAvailable, renewalProfileID == selected, serverDue == due,
                  ServerSigningReview(plan: plan, profile: profile, bindings: [:]).matches(verified) else { throw MobileAPIError.reviewChanged }
            _ = try await client.scheduleServerRenewal(appID: item.id, profileID: selected, due: due)
            if currentSession { message = "已保存服务器计划。" }
        }
        catch { if currentSession { message = "计划提交未确认，请先刷新列表：" + error.localizedDescription } }
        busy = false; await loadServerPlans()
    }
    @MainActor private func rescheduleServerPlan(_ id: String) async {
        guard currentSession, !busy else { return }; busy = true
        do { try await client.rescheduleServerRenewal(id:id,due:serverDue); message = "已修改计划时间，仍固定原始 IPA 与签名配置。" }
        catch { message = "改期未确认，请刷新计划列表。" + error.localizedDescription }
        busy = false; await loadServerPlans()
    }
    @MainActor private func cancelServerPlan(_ id: String) async {
        guard currentSession, !busy else { return }; busy = true
        do { try await client.cancelServerRenewal(id: id) } catch { message = error.localizedDescription }
        busy = false; await loadServerPlans()
    }
    @MainActor private func showServerPlanJob(_ record: ServerRenewalRecord) async {
        guard currentSession, !busy else { return }; busy = true; defer { busy = false }
        do {
            let detail = try await client.fetchJobDetail(jobID: record.id, expectedEpoch: sourceEpoch)
            guard detail.appId == item.id, detail.profileId == record.profile_id else { throw MobileAPIError.invalidResponse }
            jobDetail = detail; receipt = ServerSignReceipt(id: detail.id, app_id: detail.appId, profile_id: detail.profileId, status: detail.status)
        } catch { message = error.localizedDescription }
    }
    @MainActor private func reloadTracked() {
        guard currentSession else { return }
        do { tracked = try client.trackedJobs(appID: item.id); renewal = try client.renewalPlan(appID: item.id) } catch { message = error.localizedDescription }
    }
    @MainActor private func executeRenewal() async {
        guard currentSession, originalAvailable, !busy, renewal?.isDue() == true else { return }; busy = true; defer { busy = false; reloadTracked() }
        do {
            guard let plan, let profile = plan.profile else { throw MobileAPIError.noProfileCandidate }
            let value = try await client.submitServerPreset(appID: item.id, profileID: profile.id,
                review: ServerSigningReview(plan: plan, profile: profile, bindings: [:]))
            guard currentSession else { return }
            receipt = value; jobDetail = nil
            try client.setRenewalPlan(appID: item.id, due: nil)
            message = "续签任务已入队；请查询实际结果。"
        } catch { message = error.localizedDescription + "；先查询原任务，不要重复提交。" }
    }
    @MainActor private func recover(_ record: ServerJobRecord) async {
        guard currentSession, !busy else { return }; busy = true; defer { busy = false; reloadTracked() }
        do { let detail = try await client.recoverJob(record); jobDetail = detail; receipt = ServerSignReceipt(id: detail.id, app_id: detail.appId, profile_id: detail.profileId, status: detail.status); message = "原任务已核对。" }
        catch { message = "未确认原任务：" + error.localizedDescription }

    }
    @MainActor private func preview() async {
        guard currentSession, originalAvailable, !busy else { return }; busy = true; defer { busy = false }
        plan = nil
        do {
            let fresh = try await client.syncPlan(appID: item.id, expectedEpoch: sourceEpoch)
            guard currentSession, originalAvailable, !Task.isCancelled else { return }
            guard fresh.source_bundle_id == item.bundle_id else { throw MobileAPIError.invalidResponse }
            plan = fresh
        } catch { if currentSession { message = error.localizedDescription } }
    }
    @MainActor private func retrieve() async {
        guard currentSession, canRetrieve, !busy else { return }; busy = true; defer { busy = false }
        do {
            let url = try await client.retrieveArtifact(kind: kind, id: item.id, vault: vault)
            guard currentSession else { return }
            vault.refresh()
            downloadedFile = LocalFileDeletionApproval.capture(url)
            message = "已取回：" + url.lastPathComponent
        }
        catch { message = error.localizedDescription }
    }
    @MainActor private func submit() async {
        guard currentSession, originalAvailable, plan?.state == "AUTO_PROFILE_SELECTED", !busy else { return }; busy = true; defer { busy = false; reloadTracked() }
        do {
            guard receipt == nil, let plan, let profile = plan.profile else { throw MobileAPIError.noProfileCandidate }
            let result = try await client.submitServerPreset(appID: item.id, profileID: profile.id,
                review: ServerSigningReview(plan: plan, profile: profile, bindings: [:]))
            guard currentSession else { return }
            receipt = result; jobDetail = nil; message = "已确认任务：" + result.id + " · " + result.status
        }
        catch { message = error.localizedDescription + "；先核对任务列表再重试。" }
    }
    @MainActor private func refreshJob(_ id: String) async {
        guard currentSession, !busy else { return }; busy = true; defer { busy = false }
        do {
            if let record = tracked.first(where: { $0.id == id }) { jobDetail = try await client.recoverJob(record); reloadTracked() }
            else { jobDetail = try await client.fetchJobDetail(jobID: id, expectedEpoch: sourceEpoch) }
        } catch { message = error.localizedDescription }
    }
    @MainActor private func retrieveSigned(_ id: String) async {
        guard currentSession, !busy else { return }; busy = true; defer { busy = false }
        do {
            let url = try await client.retrieveArtifact(kind: .signed, id: id, vault: vault)
            guard currentSession, receipt?.id == id else { return }
            vault.refresh(); downloadedSignedFile = LocalFileDeletionApproval.capture(url); downloadedSignedJobID = id
            message = "已取回：" + url.lastPathComponent
        } catch { if currentSession { message = error.localizedDescription } }
    }

}
