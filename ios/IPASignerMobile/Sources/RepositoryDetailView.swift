import SwiftUI

struct RepositoryDetailView: View {
    let source: QuickSource
    @StateObject private var vault = DocumentVault()
    @StateObject private var downloader = RemoteDownloadService()
    @State private var packages: [APTPackage] = []
    @State private var entries: [OpenListEntry] = []
    @State private var fetching = false
    @State private var error: String?
    @State private var searchText = ""
    @State private var selectedPackageIDs = Set<String>()
    @State private var currentPath = "/"
    @State private var batchTask: Task<Void, Never>?
    @State private var aptUsername = ""
    @State private var aptPassword = ""
    @State private var aptCredentials: APTRepositoryCredentials?
    @State private var aptCredentialsSaved = false

    private var initialOpenListPath: String {
        let raw = source.url?.path ?? "/"
        let trimmed = raw != "/" && raw.hasSuffix("/") ? String(raw.dropLast()) : raw
        return OpenListPath.normalized(trimmed) ?? "/"
    }

    private var filteredPackages: [APTPackage] {
        packages.filter { searchText.isEmpty || $0.name.localizedCaseInsensitiveContains(searchText)
            || $0.summary.localizedCaseInsensitiveContains(searchText) }
    }

    var body: some View {
        List {
            Section("来源") {
                Text(source.title).font(.headline)
                Text(source.address).font(.footnote.monospaced()).textSelection(.enabled)
                if let url = source.url { Link("浏览器打开", destination: url) }
            }
            if fetching { ProgressView("正在读取索引…") }
            if let error { Text(error).font(.footnote).foregroundStyle(.orange) }
            if downloader.running {
                ProgressView(value: Double(downloader.completed), total: Double(max(1, downloader.total)))
                Button(signerTitle: "取消剩余下载") { batchTask?.cancel() }
                    .disabled(batchTask == nil)
            }
            if let message = downloader.message {
                Section { Text(message).font(.footnote).foregroundStyle(.secondary) }
            }
            if source.kind == .apt {
                Section("APT 付费源认证（可选）") {
                    TextField("用户名", text: $aptUsername)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    SecureField("密码 / 访问口令", text: $aptPassword)
                    HStack {
                        Button(signerTitle: "保存到 iOS 钥匙串") { saveAPTcredentials() }
                            .disabled(aptUsername.isEmpty || aptPassword.isEmpty || fetching || downloader.running)
                        if aptCredentialsSaved {
                            Button(signerTitle: "删除凭据", role: .destructive) { removeAPTcredentials() }
                                .disabled(fetching || downloader.running)
                        }
                    }
                    Text("凭据只保存在本机钥匙串。Basic 认证仅发送到该 HTTPS 软件源目录；跨域下载跳转会移除认证头。")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                Section("APT 软件包（\(filteredPackages.count)）") {
                    ForEach(filteredPackages) { pkg in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(alignment: .top) {
                                Button {
                                    if selectedPackageIDs.contains(pkg.id) { selectedPackageIDs.remove(pkg.id) }
                                    else { selectedPackageIDs.insert(pkg.id) }
                                } label: {
                                    SignerGlyph(icon: selectedPackageIDs.contains(pkg.id) ? "ActionCheck" : "ActionUnselected")
                                }
                                .buttonStyle(.plain)
                                .disabled(pkg.sha256 == nil || downloader.running)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(pkg.name).font(.subheadline.bold())
                                    Text("\(pkg.version) · \(pkg.summary.prefix(150))")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                            }
                            if pkg.sha256 == nil {
                                Text("缺少 SHA-256，暂不提供自动下载")
                                    .font(.caption2).foregroundStyle(.orange)
                            } else {
                                Button(signerTitle: "单独保存 DEB") { enqueueDownload(ids: [pkg.id]) }
                                    .font(.caption).disabled(downloader.running)
                            }
                        }
                    }
                    if !selectedPackageIDs.isEmpty {
                        Button(signerTitle: "批量下载选中的 \(selectedPackageIDs.count) 项") {
                            enqueueDownload(ids: selectedPackageIDs)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(downloader.running)
                    }
                    Text("单批最多 20 项，逐项校验 SHA-256。包索引来自第三方，SHA-256 仅用于传输完整性，不替代源签名验证。")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            } else if source.kind == .openList {
                Section("OpenList 目录") {
                    Text(currentPath).font(.caption.monospaced()).textSelection(.enabled)
                    if let parent = OpenListPath.parent(of: currentPath, boundedBy: initialOpenListPath) {
                        Button(signerTitle: "返回上级目录") { currentPath = parent; Task { await refresh() } }
                            .disabled(fetching)
                    }
                    ForEach(entries) { entry in
                        HStack {
                            Image(systemName: entry.isDirectory ? "folder.fill" : "doc")
                            VStack(alignment: .leading) {
                                Text(entry.name)
                                if !entry.isDirectory {
                                    Text(ByteCountFormatter.string(fromByteCount: entry.size, countStyle: .file))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if entry.isDirectory {
                                Button(signerTitle: "打开") {
                                    guard let next = OpenListPath.appending(entry.name, to: currentPath) else { return }
                                    currentPath = next
                                    Task { await refresh() }
                                }.disabled(fetching)
                            } else if let safeURL = entry.safeURL {
                                Button(signerTitle: "保存") {
                                    Task { await downloader.download(safeURL, suggestedName: entry.name, into: vault) }
                                }.disabled(downloader.running)
                            } else {
                                Text("无公开下载链接").font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            Section {
                Button(signerTitle: "刷新索引") { Task { await refresh() } }.disabled(fetching)
                Text("APT 支持 Packages、Packages.gz、Packages.xz、Packages.zst；可选 Basic 认证凭据保存在本机钥匙串。下载仍要求 SHA-256，DEB 不会在 iOS 上执行安装。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .navigationTitle(source.title)
        .searchable(text: $searchText, prompt: "搜索包名与描述")
        .task {
            if source.kind == .openList { currentPath = initialOpenListPath }
            if source.kind == .apt {
                do {
                    aptCredentials = try APTRepositoryCredentialVault.load(sourceID: source.id)
                    if let aptCredentials {
                        aptUsername = aptCredentials.username
                        aptCredentialsSaved = true
                    }
                } catch { self.error = error.localizedDescription }
            }
            await refresh()
        }
        .onDisappear { batchTask?.cancel() }
    }

    @MainActor private func enqueueDownload(ids: Set<String>) {
        guard batchTask == nil, let root = source.url else { return }
        do {
            let items = try APTBatchPlan.plan(packages: packages, selectedIDs: ids, root: root)
            error = nil
            batchTask = Task {
                await downloader.downloadBatch(items, into: vault,
                                               credentials: aptCredentials,
                                               repositoryRoot: root)
                batchTask = nil
            }
        } catch { self.error = error.localizedDescription }
    }

    @MainActor private func saveAPTcredentials() {
        guard source.kind == .apt else { return }
        do {
            let checked = try APTRepositoryCredentials(username: aptUsername, password: aptPassword)
            try APTRepositoryCredentialVault.save(checked, sourceID: source.id)
            aptCredentials = checked
            aptCredentialsSaved = true
            aptPassword = ""
            error = nil
            Task { await refresh() }
        } catch { self.error = error.localizedDescription }
    }

    @MainActor private func removeAPTcredentials() {
        guard source.kind == .apt else { return }
        do {
            try APTRepositoryCredentialVault.remove(sourceID: source.id)
            aptCredentials = nil
            aptCredentialsSaved = false
            aptUsername = ""
            aptPassword = ""
            error = nil
            Task { await refresh() }
        } catch { self.error = error.localizedDescription }
    }

    @MainActor private func refresh() async {
        guard !fetching, let url = source.url else { return }
        fetching = true
        error = nil
        defer { fetching = false }
        do {
            if source.kind == .apt {
                packages = try await APTRepositoryClient.listPackages(root: url, credentials: aptCredentials)
                selectedPackageIDs.formIntersection(Set(packages.map(\.id)))
            }
            if source.kind == .openList {
                entries = try await OpenListClient.list(root: url, subpath: currentPath)
            }
        } catch { self.error = error.localizedDescription }
    }
}
