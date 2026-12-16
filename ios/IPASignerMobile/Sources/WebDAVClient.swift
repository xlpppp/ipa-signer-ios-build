import Foundation
import SwiftUI

struct DAVFile: Identifiable {
    let href: String
    let name: String
    let directory: Bool
    let size: Int64
    var id: String { href }
}

private final class DAVXMLParser: NSObject, XMLParserDelegate {
    private(set) var items: [DAVFile] = []
    private var href = ""
    private var isDirectory = false
    private var size: Int64 = 0
    private var currentField = ""
    private var buffer = ""

    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String]) {
        let element = elementName.lowercased().split(separator: ":").last.map(String.init) ?? ""
        currentField = element
        if element == "response" { href = ""; isDirectory = false; size = 0 }
        if element == "collection" { isDirectory = true }
        if element == "href" || element == "getcontentlength" { buffer = "" }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if currentField == "href" || currentField == "getcontentlength" { buffer += string }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?) {
        let element = elementName.lowercased().split(separator: ":").last.map(String.init) ?? ""
        if element == "href" { href = buffer.trimmingCharacters(in: .whitespacesAndNewlines) }
        if element == "getcontentlength" { size = max(0, Int64(buffer.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0) }
        if element == "response", !href.isEmpty {
            let readable = (href.removingPercentEncoding ?? href).split(separator: "/").last.map(String.init) ?? "/"
            if items.count < 300 { items.append(DAVFile(href: href, name: readable, directory: isDirectory, size: size)) }
        }
        currentField = ""
    }
}

private final class DAVRedirectGuard: NSObject, URLSessionTaskDelegate {
    let root: URL
    let allowLocalHTTP: Bool
    init(root: URL, allowLocalHTTP: Bool) {
        self.root = root
        self.allowLocalHTTP = allowLocalHTTP
    }
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        // Never forward WebDAV Basic credentials to another origin or path.
        guard let url = request.url,
              (URLScope.contains(root: root, candidate: url) ||
               (allowLocalHTTP && LocalDAVHTTPPolicy.contains(root: root, candidate: url))) else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

enum DAVError: LocalizedError {
    case invalidAddress, unauthorized, badResponse, unsafePath, readOnlyLocalShare
    var errorDescription: String? {
        switch self {
        case .invalidAddress: return "WebDAV 地址必须为 HTTPS，或显式启用 RFC1918 私有局域网 HTTP。"
        case .unauthorized: return "服务器拒绝访问，请检查用户名和密码。"
        case .badResponse: return "服务器未返回有效的 WebDAV 响应。"
        case .unsafePath: return "远程路径越过共享根目录，已阻断。"
        case .readOnlyLocalShare: return "局域网 HTTP 写入默认关闭；需要客户端和服务端分别授权。"
        }
    }
}

struct WebDAVClient {
    let root: URL
    let username: String
    let password: String
    let isLocalHTTP: Bool
    let allowLocalWrites: Bool

    init(address: String, username: String, password: String,
         allowLocalHTTP: Bool = false, allowLocalWrites: Bool = false) throws {
        let text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: text),
              components.host != nil, components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil, let url = components.url else {
            throw DAVError.invalidAddress
        }
        let scheme = components.scheme?.lowercased()
        let localHTTP = scheme == "http" && allowLocalHTTP && LocalDAVHTTPPolicy.isAllowedRoot(url)
        guard scheme == "https" || localHTTP else { throw DAVError.invalidAddress }
        self.root = url
        self.username = username
        self.password = password
        self.isLocalHTTP = localHTTP
        self.allowLocalWrites = localHTTP && allowLocalWrites
    }

    private func checked(_ href: String) throws -> URL {
        guard !href.contains("\\"), !href.unicodeScalars.contains(where: { $0.value < 32 }),
              let result = URL(string: href, relativeTo: root)?.absoluteURL,
              (URLScope.contains(root: root, candidate: result) ||
               (isLocalHTTP && LocalDAVHTTPPolicy.contains(root: root, candidate: result))) else {
            throw DAVError.unsafePath
        }
        return result
    }

    private func request(_ url: URL, method: String) -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = 35
        req.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        if !username.isEmpty {
            let encoded = Data("\(username):\(password)".utf8).base64EncodedString()
            req.setValue("Basic \(encoded)", forHTTPHeaderField: "Authorization")
        }
        return req
    }

    private func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        return URLSession(configuration: config,
                           delegate: DAVRedirectGuard(root: root, allowLocalHTTP: isLocalHTTP),
                           delegateQueue: nil)
    }

    func list(at href: String? = nil) async throws -> [DAVFile] {
        let url = try checked(href ?? root.absoluteString)
        var req = request(url, method: "PROPFIND")
        req.setValue("1", forHTTPHeaderField: "Depth")
        req.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data("<?xml version=\"1.0\"?><d:propfind xmlns:d=\"DAV:\"><d:prop><d:resourcetype/><d:getcontentlength/></d:prop></d:propfind>".utf8)
        let client = session()
        defer { client.invalidateAndCancel() }
        let (data, response) = try await client.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw DAVError.badResponse }
        if http.statusCode == 401 || http.statusCode == 403 { throw DAVError.unauthorized }
        guard http.statusCode == 207 && data.count <= 2_000_000 else { throw DAVError.badResponse }
        let parserDelegate = DAVXMLParser()
        let parser = XMLParser(data: data)
        parser.delegate = parserDelegate
        guard parser.parse() else { throw DAVError.badResponse }
        return parserDelegate.items.filter { (try? checked($0.href)) != nil &&
            (try? checked($0.href)) != url }
    }

    func download(_ file: DAVFile, vault: DocumentVault) async throws {
        let url = try checked(file.href)
        guard !file.directory else { throw DAVError.unsafePath }
        let client = session()
        defer { client.invalidateAndCancel() }
        let (temp, response) = try await client.download(for: request(url, method: "GET"))
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { throw DAVError.badResponse }
        let name = file.name
        guard IncomingDocumentPolicy.allowedName(name),
              IncomingDocumentPolicy.extensions.contains(URL(fileURLWithPath: name).pathExtension.lowercased()) else { throw DAVError.unsafePath }
        let work = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: work) }
        let named = work.appendingPathComponent(name)
        try FileManager.default.moveItem(at: temp, to: named)
        _ = try await vault.importFile(named)
    }

    func upload(_ file: VaultFile, to href: String? = nil) async throws {
        guard !isLocalHTTP || allowLocalWrites else { throw DAVError.readOnlyLocalShare }
        let base = try checked(href ?? root.absoluteString)
        guard !file.name.contains("/"), !file.name.contains("\\") else { throw DAVError.unsafePath }
        let target = try DAVMutationPlan.child(root: root, directory: base,
                                              name: file.name, isDirectory: false)
        var req = request(target, method: "PUT")
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        req.setValue("*", forHTTPHeaderField: "If-None-Match") // Never silently overwrite remote files.
        let client = session()
        defer { client.invalidateAndCancel() }
        let (_, response) = try await client.upload(for: req, fromFile: file.url)
        guard let http = response as? HTTPURLResponse, [200, 201, 204].contains(http.statusCode) else {
            throw DAVError.badResponse
        }
    }

    /// Mutations are intentionally limited to the configured root. No recursion.
    func createFolder(_ name: String, in href: String? = nil) async throws {
        guard !isLocalHTTP || allowLocalWrites else { throw DAVError.readOnlyLocalShare }
        let folder = try checked(href ?? root.absoluteString)
        let destination = try DAVMutationPlan.child(root: root, directory: folder,
                                                   name: name, isDirectory: true)
        let client = session()
        defer { client.invalidateAndCancel() }
        let (_, response) = try await client.data(for: request(destination, method: "MKCOL"))
        guard let http = response as? HTTPURLResponse, http.statusCode == 201 else {
            throw DAVError.badResponse
        }
    }

    func rename(_ file: DAVFile, to name: String) async throws {
        guard !isLocalHTTP || allowLocalWrites else { throw DAVError.readOnlyLocalShare }
        let source = try checked(file.href)
        let target = try DAVMutationPlan.rename(root: root, source: source,
                                                 name: name, directory: file.directory)
        var req = request(source, method: "MOVE")
        req.setValue(target.absoluteString, forHTTPHeaderField: "Destination")
        req.setValue("F", forHTTPHeaderField: "Overwrite")
        let client = session()
        defer { client.invalidateAndCancel() }
        let (_, response) = try await client.data(for: req)
        guard let http = response as? HTTPURLResponse, [201, 204].contains(http.statusCode) else {
            throw DAVError.badResponse
        }
    }

    /// File only; directory recursive DELETE is deliberately unsupported.
    func deleteFile(_ file: DAVFile) async throws {
        guard !isLocalHTTP || allowLocalWrites else { throw DAVError.readOnlyLocalShare }
        let source = try checked(file.href)
        try DAVMutationPlan.allowFileDelete(root: root, source: source,
                                             directory: file.directory)
        let client = session()
        defer { client.invalidateAndCancel() }
        let (_, response) = try await client.data(for: request(source, method: "DELETE"))
        guard let http = response as? HTTPURLResponse, [200, 204].contains(http.statusCode) else {
            throw DAVError.badResponse
        }
    }
}

struct WebDAVView: View {
    let initialRoot: URL?
    init(initialRoot: URL? = nil) { self.initialRoot = initialRoot }

    @AppStorage("ipaSigner.davServer") private var savedAddress = ""
    @AppStorage("ipaSigner.davUsername") private var savedUsername = ""
    @State private var draftAddress = ""
    @State private var password = ""
    @State private var allowLocalHTTP = false
    @State private var allowLocalWrites = false
    @State private var files: [DAVFile] = []
    @State private var currentPath: String?
    @State private var busy = false
    @State private var error: String?
    @StateObject private var vault = DocumentVault()
    @State private var pickedUpload: String = ""
    @State private var newFolderName = ""
    @State private var renameName = ""
    @State private var renameTarget: DAVFile?
    @State private var deleteTarget: DAVFile?
    @State private var renamePresented = false
    @State private var deletePresented = false

    var body: some View {
        Form {
            Section("WebDAV 客户端") {
                TextField("https://dav.example.com/... or http://192.168.1.10:8765/dav/", text: $draftAddress)
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                TextField("用户名", text: $savedUsername).textInputAutocapitalization(.never)
                SecureField("密码（仅本次会话）", text: $password)
                Toggle("允许 HTTP 私有局域网地址（默认关闭）", isOn: $allowLocalHTTP)
                Toggle("允许 HTTP 局域网写入（默认关闭）", isOn: $allowLocalWrites)
                    .disabled(!allowLocalHTTP)
                Text("仅允许可信私有 IPv4 地址。HTTP Basic 明文传输，写入需对方服务端另行授权；上传不覆盖同名文件，不能递归删除。")
                    .font(.caption).foregroundStyle(.orange)
                Button(signerTitle: "连接并列出文件") {
                    do {
                        let dav = try makeClient(address: draftAddress)
                        savedAddress = dav.root.absoluteString
                        currentPath = nil
                        Task { await refresh() }
                    } catch { self.error = error.localizedDescription }
                }
                    .disabled(busy)
                Text("密码只存在当前页面内存，不保存到 UserDefaults、仓库或日志。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let error { Section { Text(error).foregroundStyle(.orange).font(.footnote) } }
            Section("远程文件") {
                if busy { ProgressView() }
                ForEach(files) { file in
                    HStack {
                        Image(systemName: file.directory ? "folder" : "doc")
                        VStack(alignment: .leading, spacing: 2) {
                            Text(file.name)
                            Text(ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(signerTitle: file.directory ? "进入" : "下载") {
                            if file.directory { currentPath = file.href; Task { await refresh() } }
                            else { Task { await download(file) } }
                        }
                        .disabled(busy)
                        if mayMutate {
                        Menu {
                            Button(signerTitle: "重命名") {
                                renameTarget = file
                                renameName = file.name
                                renamePresented = true
                            }
                            if !file.directory {
                                Button(signerTitle: "删除远程文件", role: .destructive) {
                                    deleteTarget = file
                                    deletePresented = true
                                }
                            }
                        } label: { SignerGlyph(icon: SignerActionIcon.forSymbol("ellipsis.circle")).accessibilityLabel("更多操作") }
                        .disabled(busy)
                        }
                    }
                }
                Button(signerTitle: "返回根目录") { currentPath = nil; Task { await refresh() } }.disabled(busy)
            }
            if mayMutate {
            Section("新建远程文件夹") {
                TextField("文件夹名称（不能包含路径）", text: $newFolderName)
                    .textInputAutocapitalization(.never)
                Button(signerTitle: "新建文件夹（MKCOL）") { Task { await createFolder() } }
                    .disabled(busy || !DAVMutationPlan.safeName(newFolderName))
            }
            Section("上传本地文件") {
                Picker("文件", selection: $pickedUpload) {
                    Text("选择文件").tag("")
                    ForEach(vault.files) { file in Text(file.name).tag(file.url.path) }
                }
                Button(signerTitle: "上传（PUT）") { Task { await upload() } }
                    .disabled(busy || pickedUpload.isEmpty)
            }
            } else {
                Section("局域网只读模式") {
                    Text("局域网写入需要明确打开客户端开关，同时确认对方已启动允许写入的分享服务。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("WebDAV")
        .onAppear {
            if let initialRoot {
                // A discovered device must never inherit another server's credentials.
                draftAddress = initialRoot.absoluteString
                savedAddress = initialRoot.absoluteString
                savedUsername = ""
                password = ""
                allowLocalHTTP = true
                allowLocalWrites = false
            } else if draftAddress.isEmpty { draftAddress = savedAddress }
        }
        .alert("重命名远程项目", isPresented: $renamePresented) {
            TextField("新名称", text: $renameName)
            Button("取消", role: .cancel) { renameTarget = nil }
            Button("确定") { Task { await renameSelected() } }
        } message: { Text("不覆盖已有文件；只能在原目录内重命名。") }
        .alert("确认删除远程文件？", isPresented: $deletePresented) {
            Button("取消", role: .cancel) { deleteTarget = nil }
            Button("删除", role: .destructive) { Task { await deleteSelected() } }
        } message: { Text("此操作不可撤销；不支持递归删除文件夹。") }
    }

    private var mayMutate: Bool {
        let address = draftAddress.isEmpty ? savedAddress : draftAddress
        return !address.lowercased().hasPrefix("http://") ||
               (allowLocalHTTP && allowLocalWrites)
    }

    private func makeClient(address: String? = nil) throws -> WebDAVClient {
        try WebDAVClient(address: address ?? savedAddress, username: savedUsername,
                         password: password, allowLocalHTTP: allowLocalHTTP,
                         allowLocalWrites: allowLocalWrites)
    }

    @MainActor private func createFolder() async {
        guard !busy else { return }
        busy = true
        error = nil
        defer { busy = false }
        do {
            let dav = try makeClient()
            try await dav.createFolder(newFolderName, in: currentPath)
            newFolderName = ""
            files = try await dav.list(at: currentPath)
        } catch { self.error = error.localizedDescription }
    }

    @MainActor private func renameSelected() async {
        guard !busy, let target = renameTarget else { return }
        renameTarget = nil
        busy = true
        error = nil
        defer { busy = false }
        do {
            let dav = try makeClient()
            try await dav.rename(target, to: renameName)
            files = try await dav.list(at: currentPath)
        } catch { self.error = error.localizedDescription }
    }

    @MainActor private func deleteSelected() async {
        guard !busy, let target = deleteTarget else { return }
        deleteTarget = nil
        busy = true
        error = nil
        defer { busy = false }
        do {
            let dav = try makeClient()
            try await dav.deleteFile(target)
            files = try await dav.list(at: currentPath)
        } catch { self.error = error.localizedDescription }
    }

    @MainActor private func refresh() async {
        guard !busy else { return }
        busy = true
        error = nil
        defer { busy = false }
        do { files = try await makeClient().list(at: currentPath) }
        catch { self.error = error.localizedDescription }
    }

    @MainActor private func download(_ file: DAVFile) async {
        guard !busy else { return }
        busy = true
        error = nil
        defer { busy = false }
        do { try await makeClient().download(file, vault: vault) }
        catch { self.error = error.localizedDescription }
    }

    @MainActor private func upload() async {
        guard !busy, let selected = vault.files.first(where: { $0.url.path == pickedUpload }) else { return }
        busy = true
        error = nil
        defer { busy = false }
        do { try await makeClient().upload(selected, to: currentPath) }
        catch { self.error = error.localizedDescription }
    }
}
