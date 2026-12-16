import Foundation
import CryptoKit
import SwiftUI


/// Reject redirect attempts to a different origin before the client follows them.
private final class PublicIndexRedirectGuard: NSObject, URLSessionDownloadDelegate {
    private let origin: URL
    private let maxBytes: Int64
    private let authorizationHeader: String?
    init(_ origin: URL, maxBytes: Int, authorizationHeader: String? = nil) {
        self.origin = origin
        self.maxBytes = Int64(maxBytes)
        self.authorizationHeader = authorizationHeader
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) { }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        if totalBytesWritten > maxBytes { downloadTask.cancel() }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        guard let target = request.url,
              target.scheme?.lowercased() == "https", target.user == nil, target.password == nil,
              URLScope.contains(root: origin, candidate: target) else {
            completionHandler(nil)
            return
        }
        var safeRequest = request
        if let authorizationHeader { safeRequest.setValue(authorizationHeader, forHTTPHeaderField: "Authorization") }
        completionHandler(safeRequest)
    }
}

enum PublicIndexTransport {
    /// Download to a temporary file; never allocate arbitrary remote response bytes.
    static func load(_ request: URLRequest, origin: URL, maximumBytes: Int,
                     authorizationHeader: String? = nil) async throws -> (Data, HTTPURLResponse) {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.timeoutIntervalForResource = 35
        let session = URLSession(configuration: config, delegate: PublicIndexRedirectGuard(origin, maxBytes: maximumBytes, authorizationHeader: authorizationHeader), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (temporary, response) = try await session.download(for: request)
        guard let http = response as? HTTPURLResponse,
              let final = response.url, final.scheme?.lowercased() == "https",
              final.host?.lowercased() == origin.host?.lowercased(),
              final.port == origin.port else { throw RepositoryClientError.unsafeURL }
        let size = (try? temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? -1
        guard size >= 0 && size <= maximumBytes else { throw RepositoryClientError.tooLarge }
        return (try Data(contentsOf: temporary), http)
    }
}

enum APTRepositoryClient {
    static func listPackages(root: URL,
                             credentials: APTRepositoryCredentials? = nil) async throws -> [APTPackage] {
        guard root.scheme?.lowercased() == "https", root.host != nil,
              root.user == nil, root.password == nil, root.query == nil,
              root.fragment == nil else { throw RepositoryClientError.unsafeURL }
        let base = root.appendingPathComponent("", isDirectory: true)
        // Prefer compressed indexes to avoid downloading the larger plain index
        // when a repository publishes several equivalent formats.
        let candidates: [(String, APTIndexCompression)] = [
            ("Packages.zst", .zstd), ("Packages.xz", .xz),
            ("Packages.gz", .gzip), ("Packages", .plain)
        ]
        let authorization = credentials?.authorizationHeader
        for (name, format) in candidates {
            let url = base.appendingPathComponent(name)
            var req = URLRequest(url: url)
            req.timeoutInterval = 20
            if let authorization { req.setValue(authorization, forHTTPHeaderField: "Authorization") }
            let (data, http) = try await PublicIndexTransport.load(
                req, origin: root, maximumBytes: APTIndexDecoder.maximumBytes,
                authorizationHeader: authorization)
            if http.statusCode == 404 { continue }
            if http.statusCode == 401 || http.statusCode == 403 { throw RepositoryClientError.forbidden }
            guard http.statusCode == 200 else { throw RepositoryClientError.invalidResponse }
            let decoded = try APTIndexDecoder.decode(data, format: format)
            return APTParser.parse(decoded)
        }
        throw RepositoryClientError.invalidResponse
    }
}

struct OpenListEntry: Identifiable {
    let name: String
    let size: Int64
    let isDirectory: Bool
    let safeURL: URL?
    var id: String { name }
}

enum OpenListClient {
    static func list(root: URL, subpath: String = "/") async throws -> [OpenListEntry] {
        guard root.scheme?.lowercased() == "https", root.user == nil,
              root.password == nil, root.query == nil, root.fragment == nil,
              let validPath = OpenListPath.normalized(subpath) else { throw RepositoryClientError.unsafeURL }
        var parts = URLComponents()
        parts.scheme = "https"
        parts.host = root.host
        parts.port = root.port
        parts.path = "/api/fs/list"
        guard let url = parts.url else { throw RepositoryClientError.unsafeURL }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 20
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["path": validPath, "password": "", "page": 1, "per_page": 200, "refresh": false])
        let (data, http) = try await PublicIndexTransport.load(req, origin: root, maximumBytes: 2_000_000)
        guard http.statusCode == 200,
              let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let code = json["code"] as? Int, code == 200,
              let payload = json["data"] as? [String: Any],
              let list = payload["content"] as? [[String: Any]] else {
            throw RepositoryClientError.forbidden
        }
        return list.prefix(200).compactMap { row -> OpenListEntry? in
            guard let name = row["name"] as? String, OpenListPath.safeComponent(name) else { return nil }
            let rawURL = row["raw_url"] as? String ?? ""
            let direct = URL(string: rawURL)
            let safe: URL? = (direct?.scheme?.lowercased() == "https" &&
                              direct?.user == nil && direct?.password == nil) ? direct : nil
            return OpenListEntry(name: name, size: (row["size"] as? NSNumber)?.int64Value ?? 0,
                                 isDirectory: row["is_dir"] as? Bool ?? false, safeURL: safe)
        }
    }
}

/// Public download transport: no cookies, no authorization, no TLS downgrade.
private final class PublicDownloadGuard: NSObject, URLSessionDownloadDelegate {
    private let maxBytes: Int64 = 4 * 1024 * 1024 * 1024
    private let credentialRoot: URL?
    private let authorizationHeader: String?

    init(credentialRoot: URL? = nil, authorizationHeader: String? = nil) {
        self.credentialRoot = credentialRoot
        self.authorizationHeader = authorizationHeader
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) { }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        if totalBytesWritten > maxBytes { downloadTask.cancel() }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        guard let url = request.url, url.scheme?.lowercased() == "https",
              url.user == nil, url.password == nil else {
            completionHandler(nil)
            return
        }
        var safeRequest = request
        if let root = credentialRoot, let authorizationHeader,
           APTCredentialForwardingPolicy.mayForward(root: root, candidate: url) {
            safeRequest.setValue(authorizationHeader, forHTTPHeaderField: "Authorization")
        } else {
            safeRequest.setValue(nil, forHTTPHeaderField: "Authorization")
        }
        completionHandler(safeRequest)
    }
}

@MainActor
final class RemoteDownloadService: ObservableObject {
    @Published private(set) var running = false
    @Published private(set) var completed = 0
    @Published private(set) var total = 0
    @Published var message: String?

    /// One transfer at a time per page. The vault rejects duplicate file names.
    func download(_ url: URL, suggestedName: String, into vault: DocumentVault,
                  expectedSHA256: String? = nil) async {
        guard !running else { return }
        running = true
        completed = 0
        total = 1
        message = nil
        defer { running = false }
        do {
            try await transfer(url, suggestedName: suggestedName, into: vault,
                               expectedSHA256: expectedSHA256)
            completed = 1
            message = "已保存到本地文件库"
        } catch is CancellationError { message = "下载已取消" }
        catch { message = error.localizedDescription }
    }

    /// Sequential downloads prevent unbounded concurrent transfers and RAM use.
    /// Each item is independently hash-checked before import; a failure does
    /// not create a vault file or incorrectly claim the entire batch succeeded.
    func downloadBatch(_ items: [VerifiedPackageDownload], into vault: DocumentVault,
                       credentials: APTRepositoryCredentials? = nil,
                       repositoryRoot: URL? = nil) async {
        guard !running else { return }
        guard !items.isEmpty && items.count <= 20 else {
            message = "批量下载数量必须为 1～20 项。"
            return
        }
        running = true
        completed = 0
        total = items.count
        message = nil
        defer { running = false }
        var ok = 0
        var failures: [String] = []
        for item in items {
            do {
                try Task.checkCancellation()
                try await transfer(item.url, suggestedName: item.filename, into: vault,
                                   expectedSHA256: item.sha256,
                                   credentials: credentials, credentialRoot: repositoryRoot)
                ok += 1
            } catch is CancellationError {
                message = "用户取消：成功保存 \(ok)/\(total) 项，未开始的任务未执行。"
                return
            } catch {
                failures.append(item.filename + ": " + error.localizedDescription)
            }
            completed += 1
            message = "进度 \(completed)/\(total)，成功 \(ok)，失败 \(failures.count)"
        }
        message = "下载完成：成功 \(ok)/\(total)，失败 \(failures.count)。" +
            (failures.isEmpty ? "" : " 错误：" + failures.prefix(2).joined(separator: "；"))
    }

    private func transfer(_ url: URL, suggestedName: String, into vault: DocumentVault,
                          expectedSHA256: String?,
                          credentials: APTRepositoryCredentials? = nil,
                          credentialRoot: URL? = nil) async throws {
        try Task.checkCancellation()
        guard url.scheme?.lowercased() == "https", url.host != nil,
              url.user == nil, url.password == nil,
              !suggestedName.isEmpty, suggestedName.utf8.count <= 180,
              !suggestedName.hasPrefix("."),
              !suggestedName.contains("/"), !suggestedName.contains("\\"),
              !suggestedName.unicodeScalars.contains(where: { $0.value < 32 })
        else { throw RepositoryClientError.unsafeURL }
        let authorization = credentials?.authorizationHeader
        if authorization != nil {
            guard let credentialRoot,
                  APTCredentialForwardingPolicy.mayForward(root: credentialRoot, candidate: url) else {
                throw RepositoryClientError.unsafeURL
            }
        }
        let conf = URLSessionConfiguration.ephemeral
        conf.httpCookieAcceptPolicy = .never
        conf.httpShouldSetCookies = false
        conf.timeoutIntervalForResource = 600
        let session = URLSession(configuration: conf,
                                 delegate: PublicDownloadGuard(credentialRoot: credentialRoot,
                                                               authorizationHeader: authorization),
                                 delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url)
        if let authorization { request.setValue(authorization, forHTTPHeaderField: "Authorization") }
        let (temp, response) = try await session.download(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              let final = response.url, final.scheme?.lowercased() == "https",
              final.user == nil, final.password == nil else {
            throw RepositoryClientError.invalidResponse
        }
        let size = (try? temp.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size > 0 && Int64(size) <= DocumentVault.maximumSize else {
            throw RepositoryClientError.tooLarge
        }
        if let expectedSHA256 {
            guard expectedSHA256.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil
            else { throw RepositoryClientError.invalidResponse }
            let handle = try FileHandle(forReadingFrom: temp)
            defer { try? handle.close() }
            var checksum = SHA256()
            while true {
                try Task.checkCancellation()
                let chunk = try handle.read(upToCount: 1024 * 1024) ?? Data()
                if chunk.isEmpty { break }
                checksum.update(data: chunk)
            }
            let actual = checksum.finalize().map { String(format: "%02x", $0) }.joined()
            guard actual == expectedSHA256 else { throw RepositoryClientError.checksumMismatch }
        }
        try Task.checkCancellation()
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: staging) }
        let renamed = staging.appendingPathComponent(suggestedName)
        try FileManager.default.moveItem(at: temp, to: renamed)
        _ = try vault.importFile(renamed)
    }
}
