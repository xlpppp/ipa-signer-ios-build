import SwiftUI

@MainActor
struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("ipaSigner.serverOrigin") private var storedAddress = ""
    @AppStorage("ipaSigner.operationMode") private var operationMode = "server"
    @StateObject private var portal: PortalController
    @StateObject private var native: MobileAPIClient
    @StateObject private var vault: DocumentVault
    @StateObject private var localDAV: LocalDAVServerController
    @StateObject private var localDiscovery: LocalDAVDiscoveryController
    @AppStorage(WorkspaceTab.serverKey) private var serverTab = WorkspaceTab.apps.rawValue
    @AppStorage(WorkspaceTab.standaloneKey) private var standaloneTab = WorkspaceTab.apps.rawValue
    @State private var showingLogin = false
    private var standalone: Bool { operationMode == "standalone" }
    private var selectedTab: Binding<WorkspaceTab> {
        let isLocal = standalone
        return Binding(get: { .resolve(isLocal ? standaloneTab : serverTab) }, set: { value in
            if isLocal { standaloneTab = value.rawValue } else { serverTab = value.rawValue }
        })
    }
    @State private var processingInbox = false
    @State private var showingServerSettings = false
    @State private var draftAddress = ""
    @State private var incomingMessage: String?

    @MainActor init() {
        let controller = PortalController()
        _portal = StateObject(wrappedValue: controller)
        _native = StateObject(wrappedValue: MobileAPIClient(portal: controller))
        let localVault = DocumentVault()
        _vault = StateObject(wrappedValue: localVault)
        _localDAV = StateObject(wrappedValue: LocalDAVServerController(directory: localVault.directory))
        _localDiscovery = StateObject(wrappedValue: LocalDAVDiscoveryController())
    }

    private func shareLedger() throws -> ShareUploadLedger {
        let root = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        return ShareUploadLedger(file: root.appendingPathComponent("ServerMetadata/share-uploads.json"))
    }

    private func consumeLocalImports() {
        guard let inbox = try? SharedImportQueue.inbox(), let pending = try? SharedImportQueue.readyFiles(in: inbox), !pending.isEmpty else { return }
        guard let ledger = try? shareLedger().load() else { incomingMessage = "待上传记录无法读取；未移动任何文件。"; return }
        var imported = 0
        var retained = 0
        var alreadyImported = 0
        for file in pending {
            if ledger[file.deletingLastPathComponent().lastPathComponent] != nil { retained += 1; continue }
            do {
                _ = try vault.importFile(file)
                try FileManager.default.removeItem(at: file.deletingLastPathComponent())
                imported += 1
            } catch VaultError.duplicate {
                // A completed import may have survived a previous interrupted inbox cleanup.
                // Bound foreground hashing to small duplicates. Large or different files remain queued.
                // Preserve every duplicate copy until an explicit cleanup action.
                let existing = vault.directory.appendingPathComponent(file.lastPathComponent)
                if let values = try? existing.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                   let incoming = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                   values.isRegularFile == true, values.isSymbolicLink == false,
                   incoming.isRegularFile == true, incoming.isSymbolicLink == false,
                   let size = values.fileSize, size > 0, size <= 32 * 1024 * 1024, incoming.fileSize == size,
                   let incomingHash = try? vault.sha256(VaultFile(url: file)),
                   let localHash = try? vault.sha256(VaultFile(url: existing)), incomingHash == localHash {
                    alreadyImported += 1
                } else { retained += 1 }
            } catch { retained += 1 }
        }
        incomingMessage = "分享导入：成功 \(imported) 项，相同内容待处理 \(alreadyImported) 项，其他待处理 \(retained) 项（同名文件不会覆盖）。"
    }

    private func consumeServerImports() async {
        guard operationMode == "server", !processingInbox, !native.hasMutationInProgress,
              let scope = native.serverScope, native.catalog != nil,
              let inbox = try? SharedImportQueue.inbox(),
              let pending = try? SharedImportQueue.readyFiles(in: inbox), !pending.isEmpty else { return }
        processingInbox = true; defer { processingInbox = false }
        let epoch = native.signingSessionEpoch
        do {
            let ledger = try shareLedger()
            var count = 0, retained = 0, attempted = false
            for file in pending {
                guard operationMode == "server", epoch == native.signingSessionEpoch, !Task.isCancelled else { break }
                guard file.pathExtension.lowercased() == "ipa" else { continue }
                let id = file.deletingLastPathComponent().lastPathComponent
                let previous = try ledger.load()[id]
                if previous?.state == "confirmed" {
                    // A receipt was persisted before a prior cleanup interruption.
                    try? FileManager.default.removeItem(at: file.deletingLastPathComponent()); continue
                }
                if let previous, previous.state != "queued" || (previous.scope != "unassigned" && previous.scope != scope) { retained += 1; continue }
                try ledger.record(id: id, scope: scope, state: "sending")
                attempted = true
                do {
                    _ = try await native.uploadOriginalIPA(file, expectedEpoch: epoch)
                    try ledger.record(id: id, scope: scope, state: "confirmed")
                    try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
                    count += 1
                } catch {
                    try? ledger.record(id: id, scope: scope, state: "unknown")
                    retained += 1
                    // Unknown results must be reconciled with the original server.
                    break
                }
            }
            if attempted { incomingMessage = "已确认服务器入库 \(count) 项；\(retained) 项待核对，原始待传文件保留。" }
        } catch { incomingMessage = "待上传记录无法处理，文件已保留。" }
    }

    private func importIncoming(_ url: URL) async {
        guard IncomingDocumentPolicy.accepts(url) else { return }
        if operationMode == "standalone" {
            do { let imported = try vault.importFile(url); selectedTab.wrappedValue = .files; incomingMessage = "已导入：" + imported.lastPathComponent }
            catch { incomingMessage = error.localizedDescription }
            return
        }
        guard url.pathExtension.lowercased() == "ipa" else { incomingMessage = "联网模式只上传 IPA；其他文件请切换单机模式导入。"; return }
        // Persist only an upload spool while authentication/network is unavailable.
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        do {
            let ready = try SharedImportQueue.enqueue(url, named: url.lastPathComponent, into: SharedImportQueue.inbox())
            try shareLedger().record(id: ready.deletingLastPathComponent().lastPathComponent, scope: native.serverScope ?? "unassigned", state: "queued")
            selectedTab.wrappedValue = .files
            if native.catalog == nil { await native.refresh() }
            await consumeServerImports()
            if native.catalog == nil { incomingMessage = "待上传文件已暂存，请登录服务器后自动继续。" }
        } catch { incomingMessage = "导入未完成：" + error.localizedDescription }
    }

    private var server: URL? { ServerAddress.normalized(storedAddress) }
    private var navigationScope: String { standalone ? "local" : native.signingSessionEpoch.uuidString }

    // Native tab bar gains the current system material on modern iOS, while
    // retaining the supported iOS 16 navigation and accessibility behavior.
    var body: some View {
        TabView(selection: selectedTab) {
            NavigationStack { appsPage }.id(navigationScope)
                .tabItem { Label(WorkspaceTab.apps.title, systemImage: WorkspaceTab.apps.symbol) }
                .tag(WorkspaceTab.apps)
            NavigationStack { filesPage }.id(navigationScope)
                .tabItem { Label(WorkspaceTab.files.title, systemImage: WorkspaceTab.files.symbol) }
                .tag(WorkspaceTab.files)
            NavigationStack { managementPage }.id(navigationScope)
                .tabItem { Label(WorkspaceTab.manage.title, systemImage: WorkspaceTab.manage.symbol) }
                .tag(WorkspaceTab.manage)
            NavigationStack {
                WorkspaceSettingsView(standalone: standalone, client: native, vault: vault,
                    localDAV: localDAV, discovery: localDiscovery, serverConfigured: server != nil,
                    switchMode: switchMode, configureServer: editAddress, openLogin: { showingLogin = true }, portal: portal)
            }.id(navigationScope)
                .tabItem { Label(WorkspaceTab.settings.title, systemImage: WorkspaceTab.settings.symbol) }
                .tag(WorkspaceTab.settings)
        }
        // Rebuild navigation on workspace or server session changes, never on appearance changes.
        // The state objects and all on-disk stores above survive this transition.
        .id(operationMode)
        .onAppear { configureWorkspace() }
        .onChange(of: operationMode) { _ in
            showingLogin = false
            configureWorkspace()
        }
        .sheet(isPresented: $showingServerSettings) { serverSettings }
        .sheet(isPresented: $showingLogin, onDismiss: {
            if !standalone { Task { await native.refresh() } }
        }) { NativeServerLoginView(client: native) }
            .task(id: operationMode + "|" + storedAddress + "|" + String(scenePhase == .active)) {
                guard scenePhase == .active else { return }
                if operationMode == "standalone" { consumeLocalImports(); _ = await LocalRenewalWorkspace.shared.refreshDue(); return }
                guard let server else { return }
                portal.configure(server); native.configure(server)
                // Bind shared IPA to this mode before login. No subsequent mode
                // switch may move the queued file into the standalone library.
                if let scope = native.serverScope, let inbox = try? SharedImportQueue.inbox(),
                   let pending = try? SharedImportQueue.readyFiles(in: inbox), let ledger = try? shareLedger() {
                    for file in pending where file.pathExtension.lowercased() == "ipa" {
                        let id = file.deletingLastPathComponent().lastPathComponent
                        if let records = try? ledger.load(), records[id] == nil { try? ledger.record(id: id, scope: scope, state: "queued") }
                    }
                }
                // Sync metadata only while the server workspace is active.
                while !Task.isCancelled, operationMode == "server", scenePhase == .active {
                    await native.refresh()
                    await consumeServerImports()
                    do { try await Task.sleep(nanoseconds: 30_000_000_000) } catch { break }
                }
            }
            .onOpenURL { url in Task { await importIncoming(url) } }
            .alert("文件导入", isPresented: Binding(get: { incomingMessage != nil }, set: { if !$0 { incomingMessage = nil } })) {
                Button("确定", role: .cancel) { incomingMessage = nil }
            } message: { Text(incomingMessage ?? "") }
    }

    @ViewBuilder private var appsPage: some View {
        if standalone {
            StandaloneWorkspaceView(client: native, vault: vault, localDAV: localDAV, discovery: localDiscovery)
                .navigationTitle("应用")
        } else if server != nil {
            NativeDashboardView(client: native, portal: portal, onLogin: { showingLogin = true }, vault: vault)
                .toolbar { ToolbarItem(placement: .navigationBarTrailing) { Button { showingLogin = true } label: { SignerActionLabel(title: "账户", systemImage: "person.crop.circle") } } }
        } else { setupScreen }
    }

    @ViewBuilder private var filesPage: some View {
        if standalone { LocalFilesView(client: native, vault: vault).navigationTitle("文件") }
        else if server != nil { ServerUploadView(client: native, vault: vault).navigationTitle("文件") }
        else { setupScreen }
    }

    @ViewBuilder private var managementPage: some View {
        if standalone || server != nil {
            WorkspaceManagementView(standalone: standalone, client: native, vault: vault, portal: portal,
                localDAV: localDAV, discovery: localDiscovery)
        } else { setupScreen }
    }

    private func configureWorkspace() {
        if standalone {
            if native.serverScope != nil { native.disconnect() }; if portal.server != nil { portal.disconnect() }
        }
        else {
            localDAV.stop(); localDiscovery.stop()
            if let server { portal.configure(server); native.configure(server) }
        }
    }

    private func switchMode() {
        // The existing session epoch is invalidated on a real mode change, not on tab/theme changes.
        operationMode = standalone ? "server" : "standalone"
        showingLogin = false
        configureWorkspace()
    }
    private func editAddress() { draftAddress = storedAddress; showingServerSettings = true }
    private var setupScreen: some View {
        VStack(alignment: .leading, spacing: 20) {
            Spacer()
            Image(systemName: "checkmark.shield.fill")
                .font(.system(size: 52)).foregroundStyle(.tint)
            Text("连接私有 IPA 签名平台").font(.title2.bold())
            Text("服务器地址由你配置。客户端不包含生产域名、证书、密码或签名材料。")
                .foregroundStyle(.secondary)
            TextField("https://sign.example.com", text: $draftAddress)
                .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                .textContentType(.URL).submitLabel(.done)
                .padding(12)
                .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
            Button(signerTitle: "连接服务器") { saveAddress() }
                .buttonStyle(.borderedProminent)
                .disabled(ServerAddress.normalized(draftAddress) == nil)
            Button(signerTitle: "单机模式", action: switchMode).buttonStyle(.bordered)
            Text("严格校验 HTTPS 证书；不允许关闭 TLS 校验。")
                .font(.caption).foregroundStyle(.secondary)
            Spacer()
        }
        .padding(24)
        .navigationTitle("IPA Signer")
        .onAppear { if draftAddress.isEmpty { draftAddress = storedAddress } }
    }

    private var serverSettings: some View {
        NavigationStack {
            Form {
                Section("私有平台地址") {
                    TextField("https://sign.example.com", text: $draftAddress)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    Text("只允许 HTTPS Origin，不允许嵌入用户名、密码、路径或 URL 参数。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("权限及安全") {
                    Text("原生登录仅通过 HTTPS JSON API。密码不保存；会话 Cookie 仅向当前服务器同源请求发送。切换服务器不会共享认证信息。")
                        .font(.footnote)
                }
            }
            .navigationTitle("服务器设置")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(signerTitle: "取消") { showingServerSettings = false } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(signerTitle: "保存") { saveAddress(); showingServerSettings = false }
                        .disabled(ServerAddress.normalized(draftAddress) == nil)
                }
            }
        }
    }

    private func saveAddress() {
        guard let normalized = ServerAddress.normalized(draftAddress) else { return }
        storedAddress = normalized.absoluteString
        serverTab = WorkspaceTab.apps.rawValue
        if !standalone { portal.configure(normalized); native.configure(normalized) }
    }
}
