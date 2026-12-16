import SwiftUI

struct ServerBindingReceipt: Decodable {
    let app_id: String; let profile_id: String; let bindings: [String:String]
}

struct ServerManualSigningView: View {
    let item: ServerLibraryItem
    let plan: ServerSigningPlan
    @ObservedObject var client: MobileAPIClient
    let sourceEpoch: UUID
    private var currentSession: Bool { sourceEpoch == client.signingSessionEpoch && client.catalog != nil }
    let onSubmitted: (ServerSignReceipt) -> Void
    @State private var configuration: ServerSyncConfiguration?
    @State private var profileID = ""
    @State private var choices = ServerManualChoices()
    @State private var bindings: [String:String] = [:]
    @State private var message: String?
    @State private var busy = false
    @State private var confirmBinding = false
    @State private var confirmSign = false
    @State private var dylibs: SigningDylibList?
    @State private var pluginManager = false
    @State private var schemes: [SavedSigningScheme] = []
    @State private var selectedScheme = ""
    @State private var schemeName = ""
    @State private var confirmSchemeSave = false
    @Environment(\.scenePhase) private var phase
    private var isManual: Bool { plan.family == "manual" }
    private var specialized: Bool { choices.groupSigning || choices.vpnRebundle }
    private var review: ServerSigningReview? {
        guard let configuration, plan.app_id == item.id, plan.source_bundle_id == item.bundle_id else { return nil }
        if isManual {
            guard let profile = selectedProfile, let saved = configuration.savedBindings(for: plan, profile: profile) else { return nil }
            return ServerSigningReview(plan: plan, profile: profile, bindings: saved)
        }
        guard let profile = profileID.isEmpty ? plan.profile : selectedProfile,
              !profileID.isEmpty || plan.state == "AUTO_PROFILE_SELECTED",
              configuration.profiles.filter({ $0.id == profile.id }) == [profile] else { return nil }
        return ServerSigningReview(plan: plan, profile: profile, bindings: [:])
    }
    private var canSubmit: Bool {
        guard currentSession, phase == .active, !busy, let review else { return false }
        return !isManual || (bindings == review.bindings && Set(bindings.values).count == bindings.count)
    }
    private var profiles: [ServerProfileSummary] {
        let values = configuration?.profiles ?? []
        return plan.family == "manual" ? values : values.filter { $0.bundle_pattern == plan.target_bundle_id }
    }
    private var selectedProfile: ServerProfileSummary? { profiles.first { $0.id == profileID } }
    private var plugins: [ServerPluginBinding] { configuration?.plugin_bindings.filter { $0.bundle_id == item.bundle_id } ?? [] }
    var body: some View { signConfirmation(schemeConfirmation(bindingConfirmation(modeChanges(sessionChanges(form))))) }
    private var form: some View {
        Form {
            Section("本次原始版本") {
                Text(item.title + " · v" + item.version)
                Text(item.bundle_id + " · " + item.id).font(.caption).textSelection(.enabled)
            }
            profileSection
            if isManual, !plan.source_extensions.isEmpty, let profile = selectedProfile { extensionSection(profile) }
            if isManual {
                signingModeSection
                if !specialized { schemeSection; metadataSection; cleanupSection; pluginSection; dylibSection }
            } else { presetSection }
            Section {
                Button { confirmSign = true } label: { SignerActionLabel(title: "提交服务器签名", icon: "ActionSign").frame(maxWidth: .infinity) }
                    .buttonStyle(.borderedProminent).disabled(!canSubmit)
                if busy { ProgressView() }
                if let message { Text(message).font(.caption) }
            }
        }.disabled(!currentSession).navigationTitle("签名与扩展配置")
    }
    private func sessionChanges<Content: View>(_ content: Content) -> some View {
        content
        .onChange(of: client.signingSessionEpoch) { _ in configuration = nil; profileID = ""; bindings = [:]; dylibs = nil; choices = ServerManualChoices(); confirmBinding = false; confirmSign = false; pluginManager = false; schemes = []; selectedScheme = ""; schemeName = ""; confirmSchemeSave = false }
        .task { await load() }
        .onChange(of: phase) { value in
            if value != .active { confirmBinding = false; confirmSign = false; confirmSchemeSave = false }
        }
        .onDisappear { choices.deviceUDID = "" }
    }
    private func modeChanges<Content: View>(_ content: Content) -> some View {
        content
        .onChange(of: profileID) { _ in reloadBindings() }
        .onChange(of: choices.groupSigning) { enabled in if enabled { clearIncompatibleOptions(); choices.vpnRebundle = false; choices.vpnMinimal = false } }
        .onChange(of: choices.vpnRebundle) { enabled in
            if enabled { clearIncompatibleOptions(); choices.groupSigning = false; choices.groupIdentifier = "" }
            else { choices.vpnMinimal = false }
        }
        .sheet(isPresented: $pluginManager) {
            NavigationStack {
                ServerPluginSelectionView(appID: item.id, sourceEpoch: sourceEpoch, client: client) { selected in
                    choices.pluginIDs = selected
                    Task { await reloadPluginConfig() }
                }
            }
        }
    }
    private func bindingConfirmation<Content: View>(_ content: Content) -> some View {
        content.confirmationDialog("替换该配置的扩展绑定？", isPresented: $confirmBinding, titleVisibility: .visible) {
            Button("保存绑定") { Task { await save() } }
        }
    }
    private func schemeConfirmation<Content: View>(_ content: Content) -> some View {
        content.confirmationDialog("覆盖同名签名方案？", isPresented: $confirmSchemeSave, titleVisibility: .visible) {
            Button("覆盖方案") { saveScheme() }
        }
    }
    private var signSummary: String {
        let label = review?.profile.reviewLabel ?? "请重新选择配置"
        return item.title + " · v" + item.version + "\n" + item.id + "\n" + label
    }
    private func signConfirmation<Content: View>(_ content: Content) -> some View {
        content.confirmationDialog("提交本次服务器签名？", isPresented: $confirmSign, titleVisibility: .visible) {
            Button("提交签名") { Task { await submit() } }
        } message: { Text(signSummary) }
    }
    private var profileSection: some View {
        Section("签名配置") {
            Picker("主 Profile", selection: $profileID) {
                Text(isManual ? "请选择" : "服务器自动匹配").tag("")
                ForEach(profiles) { Text($0.reviewLabel + " · " + $0.bundle_pattern).tag($0.id) }
            }.disabled(busy)
            if let profile = selectedProfile {
                Text(profile.reviewLabel).font(.caption).textSelection(.enabled)
                Text(ProfileExpiryLabel.label(profile.expiration)).font(.caption)
            }
            if !isManual, let auto = plan.profile, profileID.isEmpty {
                LabeledContent("自动匹配预览", value: auto.reviewLabel)
                Text(ProfileExpiryLabel.label(auto.expiration)).font(.caption).foregroundStyle(.secondary)
            }
            if configuration != nil, review == nil, !profileID.isEmpty || (!isManual && plan.profile != nil) {
                Text("配置已变化或绑定不一致，请返回重新读取配置。").font(.caption).foregroundStyle(.orange)
            }
        }
    }
    private func extensionSection(_ profile: ServerProfileSummary) -> some View {
        Section("扩展描述文件绑定") {
            ForEach(plan.source_extensions, id: \.self) { bid in
                Picker(bid, selection: Binding(get: { bindings[bid] ?? "" }, set: { v in if v.isEmpty { bindings.removeValue(forKey: bid) } else { bindings[bid] = v } })) {
                    Text("服务器自动匹配").tag("")
                    ForEach(profile.extensions) { Text($0.bundle_pattern + " · " + $0.id).tag($0.id) }
                }.disabled(busy)
            }
            if Set(bindings.values).count != bindings.count {
                Text("不同扩展不可重复指定同一份描述文件。").font(.caption).foregroundStyle(.orange)
            } else if let review, review.bindings != bindings {
                Text("扩展绑定尚未保存。请先保存或撤销更改，再提交签名。").font(.caption).foregroundStyle(.orange)
            }
            Button { confirmBinding = true } label: { SignerActionLabel(title: "保存到服务器", icon: "ActionSave") }
                .disabled(busy || review == nil || review?.bindings == bindings || Set(bindings.values).count != bindings.count)
            if let review, review.bindings != bindings {
                Button("撤销本次绑定更改") { reloadBindings() }.disabled(busy)
            }
            Text("保存会替换该 IPA 与主配置的现有绑定；签名时仍由服务器检查授权。") .font(.caption)
        }
    }
    private var presetSection: some View {
        Section("专用预设") {
            LabeledContent("目标 Bundle ID", value: plan.target_bundle_id)
            Text("服务器自动匹配主程序与全部扩展描述文件，不读取过期的手工绑定。实际 CMS、P12 与授权仍需核对。") .font(.caption).foregroundStyle(.secondary)
            if plan.state != "AUTO_PROFILE_SELECTED" { Text("当前没有满足专用授权的配置，请在服务器补齐主程序和扩展描述文件。") .font(.caption).foregroundStyle(.orange) }
            ForEach(plan.component_mappings ?? [], id: \.source) { mapping in
                VStack(alignment: .leading, spacing: 4) {
                    Text(mapping.target).font(.subheadline.weight(.medium))
                    Text(mapping.source).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
    private var signingModeSection: some View {
        Section("签名模式与目标") {
            if plan.capabilities?["group_sign"] == true { Toggle("App Groups 逐组件签名", isOn: $choices.groupSigning).disabled(busy || choices.vpnRebundle) }
            if plan.capabilities?["vpn_rebundle"] == true && !plan.source_extensions.isEmpty {
                Toggle("VPN Bundle ID 重映射", isOn: $choices.vpnRebundle).disabled(busy || choices.groupSigning)
                if choices.vpnRebundle && plan.capabilities?["vpn_minimal"] == true { Toggle("VPN Minimal（仅限 Surge 目标）", isOn: $choices.vpnMinimal) }
            }
            TextField("目标 Bundle ID（留空保留）", text: $choices.bundleID).textInputAutocapitalization(.never).autocorrectionDisabled()
            if choices.groupSigning { TextField("共同 App Group", text: $choices.groupIdentifier).textInputAutocapitalization(.never).autocorrectionDisabled() }
            if !plan.source_extensions.isEmpty && plan.capabilities?["strict_udid"] == true && !specialized {
                SecureField("目标 iPhone UDID（按授权需要）", text: $choices.deviceUDID).textInputAutocapitalization(.never).autocorrectionDisabled()
                Text("只用于本次服务端设备授权预检，不保存到手机方案。") .font(.caption)
            }
            if specialized { Text("专用组件模式不允许插件注入、元数据改写或清理选项；仅保留实际授权的组件。") .font(.caption).foregroundStyle(.secondary) }
        }
    }
    private var schemeSection: some View {
        Section("常用签名方案（本机）") {
            if !schemes.isEmpty {
                Picker("已保存方案", selection: $selectedScheme) {
                    Text("请选择").tag("")
                    ForEach(schemes) { Text($0.name).tag($0.name) }
                }
                Button { applyScheme() } label: { SignerActionLabel(title: "载入方案", icon: "ActionCheck") }.disabled(selectedScheme.isEmpty)
                Button(role: .destructive) { removeScheme() } label: { SignerActionLabel(title: "删除方案", icon: "ActionDelete") }.disabled(selectedScheme.isEmpty)
            }
            TextField("新方案名称", text: $schemeName)
            Button {
                let name = schemeName.trimmingCharacters(in: .whitespacesAndNewlines)
                if schemes.contains(where: { $0.name == name }) { confirmSchemeSave = true }
                else { saveScheme() }
            } label: { SignerActionLabel(title: "保存当前普通参数", icon: "ActionSave") }.disabled(schemeName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Text("按服务器及应用隔离，最多 8 组。载入仅恢复普通属性，清空目标 ID、插件、设备及清理选项；仍需确认当前证书和签名参数。") .font(.caption).foregroundStyle(.secondary)
        }.disabled(busy || configuration == nil)
    }
    private func readSchemes() {
        guard currentSession, isManual else { return }
        do { schemes = try client.savedSigningSchemes(bundleID: item.bundle_id, expectedEpoch: sourceEpoch).list() }
        catch { message = error.localizedDescription }
    }
    private func saveScheme() {
        guard currentSession, isManual, !specialized, !busy, configuration != nil else { return }
        do {
            let value = try SavedSigningScheme(name: schemeName, choices: choices)
            schemes = try client.savedSigningSchemes(bundleID: item.bundle_id, expectedEpoch: sourceEpoch).save(value)
            selectedScheme = value.name; schemeName = ""; message = "方案已保存在本机。"
        } catch { message = error.localizedDescription }
    }
    private func applyScheme() {
        guard currentSession, isManual, !specialized, !busy, configuration != nil else { return }
        do {
            let store = try client.savedSigningSchemes(bundleID: item.bundle_id, expectedEpoch: sourceEpoch)
            guard let value = try store.list().first(where: { $0.name == selectedScheme }) else { return }
            choices = try value.reviewedChoices(); message = "已载入普通参数，请核对证书、插件和签名选项后再提交。"
        } catch { message = error.localizedDescription }
    }
    private func removeScheme() {
        guard currentSession, isManual, !specialized, !busy, configuration != nil, !selectedScheme.isEmpty else { return }
        do { schemes = try client.savedSigningSchemes(bundleID: item.bundle_id, expectedEpoch: sourceEpoch).remove(name: selectedScheme); selectedScheme = ""; message = "本机方案已删除。" }
        catch { message = error.localizedDescription }
    }
    private var metadataSection: some View {
        Section("应用属性") {
            TextField("应用名称", text: $choices.displayName)
            TextField("最低 iOS 版本", text: $choices.minimumIOS)
            tri("文件访问", selection: $choices.fileAccess)
            tri("文件共享", selection: $choices.itunesSharing)
            tri("ProMotion", selection: $choices.proMotion)
            tri("iPad 全屏", selection: $choices.ipadFullscreen)
            Toggle("强制本地化名称", isOn: $choices.forceLocalizedName)
            Toggle("SHA-256 签名", isOn: $choices.sha256Only)
        }.disabled(busy)
    }
    private var cleanupSection: some View {
        Section("可选清理") {
            Toggle("移除 URL Scheme", isOn: $choices.removeURLSchemes)
            Toggle("移除 Watch 应用", isOn: $choices.removeWatch)
            Toggle("移除应用扩展", isOn: $choices.removeExtensions)
            Toggle("移除设备限制（实验性）", isOn: $choices.removeUISD)
            Toggle("签名成功后删除原始 IPA", isOn: $choices.deleteOriginalAfterSign)
            Text("清理选项默认关闭；可能影响 App 功能或后续续签。") .font(.caption).foregroundStyle(.secondary)
        }.disabled(busy)
    }
    private var pluginSection: some View {
        Section("插件注入") {
            Toggle("向扩展注入插件", isOn: $choices.injectExtensions)
            Button { pluginManager = true } label: { SignerActionLabel(title: "管理应用插件绑定", icon: "ActionSettings") }.disabled(busy)
            ForEach(plugins, id: \.plugin_id) { plugin in
                Toggle(plugin.name, isOn: Binding(get: { choices.pluginIDs.contains(plugin.plugin_id) }, set: { enabled in
                    choices.pluginIDs.removeAll { $0 == plugin.plugin_id }
                    if enabled { choices.pluginIDs.append(plugin.plugin_id) }
                }))
            }
        }.disabled(busy)
    }
    private var dylibSection: some View {
        Section("移除已注入 dylib") {
            Button { Task { await scanDylibs() } } label: { SignerActionLabel(title: "扫描当前 IPA 内嵌 dylib", icon: "ActionRefresh") }.disabled(busy)
            if let dylibs {
                if dylibs.truncated { Text("候选已截断，仍可手工指定已知加载路径。") .font(.caption).foregroundStyle(.orange) }
                ForEach(dylibs.items) { candidate in
                    Toggle(isOn: Binding(get: { choices.selectedDylibs.contains(candidate.name) }, set: { enabled in
                        choices.selectedDylibs.removeAll { $0 == candidate.name }
                        if enabled { choices.selectedDylibs.append(candidate.name) }
                    })) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(candidate.name).font(.subheadline)
                            Text("\(candidate.path_count) 处 · " + ByteCountFormatter.string(fromByteCount: candidate.size_bytes, countStyle: .file)).font(.caption).foregroundStyle(.secondary)
                        }
                    }.disabled(busy || (!choices.selectedDylibs.contains(candidate.name) && choices.selectedDylibs.count >= 50))
                }
            }
            TextField("手工指定加载名称 / 路径", text: $choices.removeDylibs, axis: .vertical).textInputAutocapitalization(.never).autocorrectionDisabled()
            Text("只移除确认属于注入插件的文件。同名文件可能一并移除，正常依赖不能随意删除。") .font(.caption).foregroundStyle(.orange)
        }.disabled(busy)
    }
    private func clearIncompatibleOptions() {
        choices.displayName = ""; choices.minimumIOS = ""; choices.fileAccess = "inherit"; choices.itunesSharing = "inherit"
        choices.proMotion = "inherit"; choices.ipadFullscreen = "inherit"; choices.pluginIDs = []
        choices.removeURLSchemes = false; choices.forceLocalizedName = false; choices.sha256Only = false
        choices.removeExtensions = false; choices.removeWatch = false; choices.removeUISD = false; choices.deleteOriginalAfterSign = false
        choices.injectExtensions = false; choices.removeDylibs = ""; choices.selectedDylibs = []; choices.deviceUDID = ""
    }
    @MainActor private func scanDylibs() async {
        guard currentSession, !busy, !specialized else { return }; busy = true; defer { busy = false }
        do { let value = try await client.signingDylibs(appID: item.id, expectedEpoch: sourceEpoch); guard currentSession else { return }; dylibs = value; choices.selectedDylibs = choices.selectedDylibs.filter { name in value.items.contains { $0.name == name } }; message = nil }
        catch { if currentSession { message = "扫描失败，请确认服务器已升级且原始 IPA 存在。" } }
    }
    @MainActor private func reloadPluginConfig() async {
        guard currentSession, !busy else { return }; busy = true; defer { busy = false }
        do {
            let previous = review
            let config = try await client.syncConfiguration()
            guard currentSession else { return }
            if let previous, !previous.matches(plan, configuration: config) { throw MobileAPIError.reviewChanged }
            configuration = config
            choices.pluginIDs = choices.pluginIDs.filter { id in plugins.contains { $0.plugin_id == id } }
        }
        catch { if currentSession { message = "绑定已保存，配置刷新未确认，请重新进入签名页面。"; configuration = nil } }
    }
    private func tri(_ title: String, selection: Binding<String>) -> some View {
        Picker(title, selection: selection) { Text("保留").tag("inherit"); Text("开启").tag("on"); Text("关闭").tag("off") }
    }
    @MainActor private func load() async {
        guard currentSession, !busy else { return }; busy = true; defer { busy = false }
        do {
            let config = try await client.syncConfiguration(); guard currentSession else { return }; configuration = config
            profileID = isManual && profiles.count == 1 ? profiles[0].id : ""
            choices.pluginIDs = plugins.map(\.plugin_id)
            func value(_ key: String, fallback: String = "") -> String {
                if case .text(let s)? = plan.options[key] { return s }; return fallback
            }
            func flag(_ key: String) -> Bool { if case .boolean(let b)? = plan.options[key] { return b }; return false }
            choices.displayName = value("display_name"); choices.bundleID = value("bundle_id"); choices.minimumIOS = value("min_ios")
            choices.fileAccess = value("file_access", fallback: "inherit"); choices.itunesSharing = value("itunes_sharing", fallback: "inherit")
            choices.proMotion = value("pro_motion", fallback: "inherit"); choices.ipadFullscreen = value("ipad_fullscreen", fallback: "inherit")
            choices.removeURLSchemes = flag("remove_url_schemes"); choices.forceLocalizedName = flag("force_localized_name"); choices.sha256Only = flag("sha256_only")
            // Destructive options always start off for explicit review; other
            // safe defaults are imported from the Web signing configuration.
            choices.injectExtensions = flag("inject_extensions")
            reloadBindings(); readSchemes()
        } catch { message = error.localizedDescription }
    }
    private func reloadBindings() {
        bindings = review?.bindings ?? [:]
    }
    @MainActor private func save() async {
        guard currentSession, phase == .active, !busy, let review, isManual, bindings != review.bindings,
              Set(bindings.values).count == bindings.count else { return }
        busy = true; defer { busy = false }
        let requested = bindings
        do {
            try await client.saveExtensionBindings(appID: item.id, profileID: profileID, bindings: requested, review: review)
            guard currentSession else { return }
            let refreshed = try await client.syncConfiguration()
            guard currentSession else { return }
            guard refreshed.savedBindings(for: plan, profile: review.profile) == requested else { throw MobileAPIError.reviewChanged }
            configuration = refreshed; reloadBindings(); message = "绑定已保存。"
        } catch {
            guard currentSession else { return }
            configuration = nil; bindings = [:]; profileID = ""
            message = "绑定未确认，请返回重新读取配置并核对。"
        }
    }
    @MainActor private func submit() async {
        guard canSubmit, let review else { return }; busy = true; defer { busy = false }
        do {
            let receipt: ServerSignReceipt
            if isManual { receipt = try await client.submitManualServer(appID: item.id, profileID: profileID, choices: choices, review: review) }
            else { receipt = try await client.submitServerPreset(appID: item.id, profileID: review.profile.id, review: review) }
            guard currentSession else { return }; onSubmitted(receipt); message = "任务已入队。"
        } catch { message = error.localizedDescription + "；返回任务记录核对。" }
    }
}
