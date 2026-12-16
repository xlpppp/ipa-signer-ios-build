import SwiftUI

struct QuickSourcesView: View {
    @StateObject private var store = QuickSourceStore()
    @State private var presentingNew = false

    var body: some View {
        List {
            Section {
                Text("收藏 GitHub Release、HTTPS 直链、OpenList、APT 软件源与 TestFlight 邀请链接。所有来源只保存在本机；不会上传 Apple ID、证书或生产配置。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if store.sources.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "shippingbox").font(.largeTitle).foregroundStyle(.secondary)
                    Text("尚无快捷来源").font(.headline)
                    Text("使用右上角的加号添加来源").font(.footnote).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 28)
            } else {
                Section("已收藏的来源") {
                    ForEach(store.sources) { source in
                        NavigationLink {
                            Group {
                                if source.kind == .apt || source.kind == .openList {
                                    RepositoryDetailView(source: source)
                                } else { QuickSourceDetailsView(source: source) }
                            }
                        } label: {
                            Label {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(source.title)
                                    Text(source.kind.rawValue).font(.caption).foregroundStyle(.secondary)
                                    Text(source.address).font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
                                }
                            } icon: {
                                Image(systemName: source.kind.icon)
                            }
                        }
                    }
                    .onDelete(perform: store.remove)
                }
            }
            Section {
                Text("来源地址不允许嵌入用户名、密码或 Token。APT 付费源可单独配置 Basic 认证，凭据只保存在本机钥匙串；GitHub Release 与 OpenList 仍按各自公开接口访问。IPA 下载后仍需使用合法 Profile 签名才能安装。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("快捷来源")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { presentingNew = true } label: { SignerGlyph(icon: SignerActionIcon.forSymbol("plus")).accessibilityLabel("添加") }
                    .accessibilityLabel("添加来源")
            }
        }
        .sheet(isPresented: $presentingNew) { NewQuickSourceView(store: store) }
    }
}

private struct NewQuickSourceView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store: QuickSourceStore
    @State private var title = ""
    @State private var kind: QuickSourceKind = .github
    @State private var address = ""
    @State private var saveFailed = false

    var body: some View {
        NavigationStack {
            Form {
                Section("快捷来源") {
                    TextField("名称", text: $title)
                    Picker("类型", selection: $kind) {
                        ForEach(QuickSourceKind.allCases) { item in
                            Text(item.rawValue).tag(item)
                        }
                    }
                    TextField(kind == .github ? "https://github.com/owner/repo" : "https://files.example.com/path", text: $address)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                Section("安全限制") {
                    Text("只允许 HTTPS 地址，不保存 URL 中的密码、查询参数或访问 Token。GitHub 类型必须填写公开仓库首页地址。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("新增来源")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(signerTitle: "取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(signerTitle: "保存") {
                        if store.add(title: title, kind: kind, address: address) {
                            dismiss()
                        } else {
                            saveFailed = true
                        }
                    }
                    .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                              QuickSourceAddress.normalized(address, kind: kind) == nil)
                }
            }
            .alert("无法保存", isPresented: $saveFailed) {
                Button("确定", role: .cancel) { }
            } message: {
                Text("请检查名称、来源地址，或是否已经收藏过该链接。")
            }
        }
    }
}

private struct QuickSourceDetailsView: View {
    let source: QuickSource
    @State private var release: GitHubRelease?
    @State private var loading = false
    @State private var errorMessage: String?
    @StateObject private var vault = DocumentVault()
    @StateObject private var downloader = RemoteDownloadService()

    var body: some View {
        List {
            Section("来源") {
                LabeledContent("类型", value: source.kind.rawValue)
                if let url = source.url {
                    Link(destination: url) {
                        Label("打开原始来源", systemImage: "safari")
                    }
                    if source.kind == .direct {
                        Button(signerTitle: "保存文件至本地文件库") {
                            Task { await downloader.download(url, suggestedName: url.lastPathComponent, into: vault) }
                        }.disabled(downloader.running)
                    }
                }
                if downloader.running { ProgressView("正在下载…") }
                if let message = downloader.message { Text(message).font(.caption).foregroundStyle(.secondary) }
            }
            if source.kind == .github {
                Section("最新 Release") {
                    if loading { ProgressView("正在查询 GitHub…") }
                    if let errorMessage {
                        Text(errorMessage).foregroundStyle(.orange).font(.footnote)
                    }
                    if let release {
                        LabeledContent("版本", value: release.tag_name)
                        if release.assets.isEmpty { Text("此版本没有公开附件") }
                        ForEach(release.assets.filter { $0.approvedURL != nil }) { asset in
                            if let url = asset.approvedURL {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(asset.name).font(.subheadline)
                                    Text(ByteCountFormatter.string(fromByteCount: asset.size, countStyle: .file))
                                        .font(.caption).foregroundStyle(.secondary)
                                    HStack {
                                        Link("打开", destination: url)
                                        Button(signerTitle: "保存至本地") {
                                            Task { await downloader.download(url, suggestedName: asset.name, into: vault) }
                                        }.disabled(downloader.running)
                                    }.font(.caption)
                                }
                            }
                        }
                    }
                    Button(signerTitle: "刷新最新版本") { Task { await refresh() } }
                        .disabled(loading)
                }
            }
            Section {
                Text("此功能负责来源收藏与公开资源发现；不自动运行、安装或给第三方 IPA 增加授权。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .navigationTitle(source.title)
        .task { if source.kind == .github { await refresh() } }
    }

    @MainActor private func refresh() async {
        guard !loading else { return }
        loading = true
        errorMessage = nil
        defer { loading = false }
        do { release = try await GitHubReleaseClient.latest(source: source) }
        catch { errorMessage = error.localizedDescription }
    }
}
