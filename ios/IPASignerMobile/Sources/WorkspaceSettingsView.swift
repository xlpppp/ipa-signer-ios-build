import SwiftUI
import UIKit
import UserNotifications

@MainActor struct WorkspaceSettingsView: View {
    let standalone: Bool
    @ObservedObject var client: MobileAPIClient
    @ObservedObject var vault: DocumentVault
    @ObservedObject var localDAV: LocalDAVServerController
    @ObservedObject var discovery: LocalDAVDiscoveryController
    let serverConfigured: Bool
    let switchMode: () -> Void
    let configureServer: () -> Void
    let openLogin: () -> Void
    @ObservedObject var portal: PortalController
    @AppStorage(AppAppearance.key) private var appearance = AppAppearance.system.rawValue
    @AppStorage(AppAccent.key) private var accent = AppAccent.mint.rawValue
    @ObservedObject private var renewal = LocalRenewalWorkspace.shared
    @ObservedObject private var installer = LocalDeviceInstaller.shared
    @State private var certificateCount: Int?
    @State private var notificationStatus = "待读取"
    @State private var showAppearance = false
    private var fileSize: String { ByteCountFormatter.string(fromByteCount: vault.files.reduce(Int64(0)) { $0 + $1.size }, countStyle: .file) }
    private var modeLabel: String { standalone ? "单机模式" : "联网模式" }
    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 15) {
                    HStack(spacing: 12) {
                        SignerIcon(symbol: "checkmark.shield.fill", size: 52)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("IPA Signer").font(.title2.bold())
                            Label(modeLabel, systemImage: standalone ? "iphone" : "cloud").font(.subheadline.weight(.medium)).foregroundStyle(Color.accentColor)
                        }
                        Spacer(minLength: 4)
                    }
                    Text(standalone ? "本机签名 · 独立文件库" : "服务器签名 · 自动同步摘要").font(.subheadline).foregroundStyle(.secondary)
                    Button(action: switchMode) {
                        SignerActionLabel(title: standalone ? "切换到联网模式" : "切换到单机模式", systemImage: "arrow.left.arrow.right")
                            .frame(maxWidth: .infinity)
                    }.buttonStyle(.bordered)
                    Text("切换模式保留各自的文件、配置和历史。") .font(.caption).foregroundStyle(.secondary)
                }.padding(18).signerHero().listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0)).listRowBackground(Color.clear)
            }
            Section("个性化") {
                Button { showAppearance = true } label: {
                    SignerSettingsRow(title: "主题", symbol: "sun.max", color: .blue, value: AppAppearance.resolve(appearance).title)
                }.buttonStyle(.plain)
                Button { showAppearance = true } label: {
                    SignerSettingsRow(title: "主题色", symbol: "paintpalette.fill", value: AppAccent.resolve(accent).title)
                }.buttonStyle(.plain)
            }
            Section(standalone ? "单机签名与设备" : "联网签名与服务") {
                if standalone {
                    NavigationLink { LocalCertificateCenterView() } label: {
                        SignerSettingsRow(title: "证书与描述文件", symbol: "checkmark.shield.fill", color: .blue, value: certificateCount.map { "\($0) 份 P12" })
                    }
                    NavigationLink { PersonalTeamAccountView(vault: vault) } label: {
                        SignerSettingsRow(title: "Apple 个人开发者账户", symbol: "person.crop.circle.badge.checkmark", color: .indigo)
                    }
                    NavigationLink { AnisetteSettingsView() } label: { SignerSettingsRow(title: "Anisette 服务器", symbol: "network", color: .teal) }
                    NavigationLink { LocalFreeRenewalView(vault: vault) } label: {
                        SignerSettingsRow(title: "后台任务与续期", symbol: "clock.arrow.circlepath", color: .purple, value: "\(renewal.plans.filter(\.automatic).count) 个自动")
                    }
                    NavigationLink { LocalInstallView(vault: vault) } label: {
                        SignerSettingsRow(title: "设备配对与安装", symbol: "iphone.and.arrow.forward", color: .indigo, value: installer.selected == nil ? "未配对" : "已保存")
                    }
                } else {
                    Button(action: configureServer) { SignerSettingsRow(title: "服务器设置", symbol: "server.rack", color: .blue, value: serverConfigured ? "已配置" : "未配置") }.buttonStyle(.plain)
                    if serverConfigured {
                        SignerSettingsRow(title:"API 兼容性",symbol:"checkmark.shield",value:client.apiCompatibilityLabel)
                        if client.apiContract?.supports("signed_webhook_status") == true {
                            NavigationLink { ServerWebhookView(client:client,sourceEpoch:client.signingSessionEpoch) } label: { SignerSettingsRow(title:"Webhook 投递记录",symbol:"bell.badge",color:.indigo) }
                        }
                        Button(action: openLogin) { SignerSettingsRow(title: "服务器账户", symbol: "person.crop.circle", value: client.catalog == nil ? "未登录" : "已登录") }.buttonStyle(.plain)
                        NavigationLink { ServerSyncView(client: client, vault: vault, portal: portal) } label: {
                            SignerSettingsRow(title: "证书与签名配置", symbol: "checkmark.shield.fill", color: .blue, value: client.catalog.map { "\($0.profiles.count) 组" })
                        }
                        NavigationLink { AppleAccountsView(client: client) } label: { SignerSettingsRow(title: "Apple 开发者账户", symbol: "person.crop.circle.badge.checkmark", color: .indigo) }
                    }
                }
            }
            Section("通知服务") {
                NavigationLink { NotificationHubView(standalone: standalone, client: client, vault: vault) } label: {
                    SignerSettingsRow(title: "通知中心", symbol: "bell.badge.fill", color: .pink, value: notificationStatus)
                }
            }
            Section("工具与存储") {
                if standalone {
                    NavigationLink { QuickSourcesView() } label: { SignerSettingsRow(title: "软件源", symbol: "shippingbox.fill", color: .blue) }
                    NavigationLink { WebDAVView() } label: { SignerSettingsRow(title: "WebDAV 客户端", symbol: "externaldrive.connected.to.line.below", color: .teal) }
                    NavigationLink { LocalDAVShareView(server: localDAV, discovery: discovery) } label: {
                        SignerSettingsRow(title: "文件传输", symbol: "arrow.left.arrow.right", color: .green, value: localDAV.isRunning ? "运行中" : "未开启")
                    }
                }
                NavigationLink { DevicePairingView() } label: { SignerSettingsRow(title: "电脑助手与 JIT", symbol: "desktopcomputer", color: .indigo) }
                NavigationLink { WorkspaceStorageView(standalone: standalone, client: client, vault: vault) } label: {
                    SignerSettingsRow(title: "数据管理", symbol: "internaldrive.fill", color: .orange, value: standalone ? fileSize : nil)
                }
            }
            Section("关于") {
                SignerSettingsRow(title: "版本", symbol: "info.circle", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "未知")
                SignerSettingsRow(title: "构建", symbol: "number", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "未知")
            }
        }.listStyle(.insetGrouped).navigationTitle("设置").navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: $showAppearance, onDismiss: { Task { await refresh() } }) {
                NavigationStack {
                    AppearanceSettingsView()
                        .toolbar { ToolbarItem(placement: .confirmationAction) { Button(signerTitle: "完成") { showAppearance = false } } }
                }
                // A presented sheet is a separate appearance presentation boundary.
                .preferredColorScheme(AppAppearance.resolve(appearance).colorScheme)
                .tint(AppAccent.resolve(accent).color).accentColor(AppAccent.resolve(accent).color)
            }
            .task { await refresh() }
            .refreshable { await refresh() }
    }
    private func refresh() async {
        vault.refresh()
        if standalone { certificateCount = try? LocalP12Library.entries().count }
        let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        switch status {
        case .authorized, .provisional, .ephemeral: notificationStatus = "已授权"
        case .denied: notificationStatus = "未授权"
        case .notDetermined: notificationStatus = "待授权"
        @unknown default: notificationStatus = "未知"
        }
    }
}

@MainActor struct WorkspaceStorageView: View {
    let standalone: Bool
    @ObservedObject var client: MobileAPIClient
    @ObservedObject var vault: DocumentVault
    private var localBytes: Int64 { vault.files.reduce(0) { $0 + $1.size } }
    private var signed: [VaultFile] { vault.files.filter { vault.classification($0) == "local-experimental-signed" } }
    private func bytes(_ size: Int64) -> String { ByteCountFormatter.string(fromByteCount: size, countStyle: .file) }
    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 14) {
                    Label("数据管理", systemImage: "internaldrive.fill").font(.title2.bold())
                    if standalone {
                        HStack { SignerMetric(title: "本机文件", value: bytes(localBytes)); SignerMetric(title: "文件数", value: String(vault.files.count)) }
                        Text("统计仅包含本机文件库，不包含钥匙串、缓存或系统存储。") .font(.caption).foregroundStyle(.secondary)
                    } else {
                        HStack {
                            SignerMetric(title: "应用版本", value: client.catalog.map { String($0.apps.count) } ?? client.lastSnapshot.map { String($0.apps.count) } ?? "—")
                            SignerMetric(title: "任务摘要", value: client.catalog.map { String($0.jobs.count) } ?? client.lastSnapshot.map { String($0.jobs.count) } ?? "—")
                        }
                        Text("仅同步服务器摘要，IPA 和签名产物仍保存在服务器。") .font(.caption).foregroundStyle(.secondary)
                    }
                }.padding(18).signerHero().listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0)).listRowBackground(Color.clear)
            }
            if standalone {
                Section("本机文件") {
                    NavigationLink { LocalFilesView(client: client, vault: vault) } label: { SignerSettingsRow(title: "文件库", symbol: "folder.fill", value: bytes(localBytes)) }
                    NavigationLink { LocalSigningHistoryView(vault: vault) } label: { SignerSettingsRow(title: "签名历史", symbol: "clock.arrow.circlepath", color: .purple, value: "\(signed.count) 个本机产物") }
                    NavigationLink { LocalFreeRenewalView(vault: vault) } label: { SignerSettingsRow(title: "续期管理", symbol: "calendar", color: .indigo) }
                }
            } else {
                Section("服务器数据") {
                    if let snapshot = client.lastSnapshot { NavigationLink { ServerSnapshotView(snapshot: snapshot) } label: { SignerSettingsRow(title: "本机历史摘要", symbol: "clock.arrow.circlepath", color: .blue) } }
                    NavigationLink { ServerUploadView(client: client, vault: vault) } label: { SignerSettingsRow(title: "待上传文件", symbol: "icloud.and.arrow.up", color: .teal) }
                }
            }
            Section { Text("本页不提供一键清空。删除文件仍使用文件库原有逐项确认，不自动删除历史、凭据或续期源。") .font(.footnote).foregroundStyle(.secondary) }
        }.listStyle(.insetGrouped).navigationTitle("数据管理").onAppear { vault.refresh() }.refreshable { vault.refresh() }
    }
}

@MainActor struct WorkspaceManagementView: View {
    let standalone: Bool
    @ObservedObject var client: MobileAPIClient
    @ObservedObject var vault: DocumentVault
    @ObservedObject var portal: PortalController
    @ObservedObject var localDAV: LocalDAVServerController
    @ObservedObject var discovery: LocalDAVDiscoveryController
    @ObservedObject private var renewal = LocalRenewalWorkspace.shared
    @ObservedObject private var installer = LocalDeviceInstaller.shared
    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 14) {
                    Label(standalone ? "设备与续期" : "服务器管理", systemImage: standalone ? "iphone" : "server.rack").font(.title2.bold())
                    HStack(spacing: 10) {
                        if standalone {
                            SignerMetric(title: "安装记录", value: String(installer.records.count))
                            SignerMetric(title: "自动续期", value: String(renewal.plans.filter(\.automatic).count))
                        } else {
                            SignerMetric(title: "签名配置", value: client.catalog.map { String($0.profiles.count) } ?? "—")
                            SignerMetric(title: "签名任务", value: client.catalog.map { String($0.jobs.count) } ?? "—")
                        }
                    }
                }.padding(18).signerHero().listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0)).listRowBackground(Color.clear)
            }
            Section("任务工作台") {
                if standalone {
                    NavigationLink { LocalTaskCenterView(vault: vault) } label: { SignerSettingsRow(title: "本机任务工作台", symbol: "list.bullet.rectangle.portrait", color: .blue, subtitle: "签名 · 入库恢复 · 安装 · 续期") }
                    NavigationLink { LocalBatchSigningView(vault: vault) } label: { SignerSettingsRow(title: "批量本机签名", symbol: "square.stack.3d.up", color: .indigo) }
                } else {
                    NavigationLink { ServerTaskCenterView(client: client, vault: vault, portal: portal, sourceEpoch: client.signingSessionEpoch) } label: { SignerSettingsRow(title: "服务器任务工作台", symbol: "list.bullet.rectangle.portrait", color: .blue, subtitle: "签名队列 · 批量操作 · 续签") }
                    .disabled(client.catalog == nil)
                }
            }
            if standalone {
                Section("签名与安装") {
                    NavigationLink { LocalDeviceAppsView(vault: vault) } label: { SignerSettingsRow(title: "已安装应用", symbol: "square.grid.2x2.fill") }
                    NavigationLink { LocalInstallView(vault: vault) } label: { SignerSettingsRow(title: "设备配对与安装", symbol: "iphone.and.arrow.forward", color: .blue) }
                    NavigationLink { LocalFreeRenewalView(vault: vault) } label: { SignerSettingsRow(title: "手动与自动续期", symbol: "calendar.badge.clock", color: .purple) }
                    NavigationLink { LocalSigningHistoryView(vault: vault) } label: { SignerSettingsRow(title: "签名历史", symbol: "clock.arrow.circlepath", color: .indigo) }
                }
                Section("授权") {
                    NavigationLink { LocalCertificateCenterView() } label: { SignerSettingsRow(title: "证书与描述文件", symbol: "checkmark.shield.fill", color: .blue) }
                    NavigationLink { PersonalTeamAccountView(vault: vault) } label: { SignerSettingsRow(title: "Apple 个人开发者账户", symbol: "person.crop.circle.badge.checkmark") }
                }
            } else {
                Section("签名与任务") {
                    NavigationLink { ServerSyncView(client: client, vault: vault, portal: portal) } label: { SignerSettingsRow(title: "应用库与签名配置", symbol: "square.stack.3d.up.fill") }
                    NavigationLink { ServerActivityView(client: client, vault: vault, sourceEpoch: client.signingSessionEpoch) } label: { SignerSettingsRow(title: "签名活动", symbol: "clock.arrow.circlepath", color: .purple) }
                    NavigationLink { AppleAccountsView(client: client) } label: { SignerSettingsRow(title: "Apple 开发者账户", symbol: "person.crop.circle.badge.checkmark", color: .blue) }
                    if let snapshot = client.lastSnapshot { NavigationLink { ServerSnapshotView(snapshot: snapshot) } label: { SignerSettingsRow(title: "历史摘要", symbol: "doc.text.magnifyingglass", color: .indigo) } }
                }
                Section("设备与文件") {
                    NavigationLink { ServerUploadView(client: client, vault: vault) } label: { SignerSettingsRow(title: "服务器文件与外部 IPA", symbol: "tray.and.arrow.down", color: .teal) }
                    NavigationLink { LocalDeviceAppsView(vault: vault) } label: { SignerSettingsRow(title: "已安装应用（配对设备）", symbol: "square.grid.2x2.fill") }
                }
            }
            Section("工具") {
                NavigationLink { DevicePairingView() } label: { SignerSettingsRow(title: "电脑助手 / JIT", symbol: "desktopcomputer", color: .indigo) }
                if standalone {
                    NavigationLink { QuickSourcesView() } label: { SignerSettingsRow(title: "软件源", symbol: "shippingbox.fill", color: .blue) }
                    NavigationLink { WebDAVView() } label: { SignerSettingsRow(title: "WebDAV", symbol: "externaldrive.connected.to.line.below", color: .teal) }
                    NavigationLink { LocalDAVShareView(server: localDAV, discovery: discovery) } label: { SignerSettingsRow(title: "局域网文件共享", symbol: "arrow.left.arrow.right", color: .green) }
                }
            }
        }.listStyle(.insetGrouped).navigationTitle("管理")
    }
}
