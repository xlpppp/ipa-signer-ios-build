import Foundation
import Network
import Security
import Darwin
import SwiftUI

struct LocalDAVCredentials {
    let username: String
    let password: String

    static func generate() throws -> LocalDAVCredentials {
        func token(_ count: Int) throws -> String {
            var bytes = [UInt8](repeating: 0, count: count)
            let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
            guard status == errSecSuccess else { throw LocalDAVServerError.randomUnavailable }
            return Data(bytes).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        return LocalDAVCredentials(username: "dav-" + (try token(9)), password: try token(24))
    }
}

enum LocalDAVServerError: LocalizedError {
    case invalidPort, randomUnavailable, directoryUnavailable
    var errorDescription: String? {
        switch self {
        case .invalidPort: return "端口必须在 1024–65535 之间。"
        case .randomUnavailable: return "无法生成安全的临时访问凭据。"
        case .directoryUnavailable: return "本地文件目录不可用。"
        }
    }
}

private final class LocalDAVSessionGate {
    private let lock = NSLock()
    private var active: [ObjectIdentifier: LocalDAVConnection] = [:]
    private var revoked = false

    func register(_ handler: LocalDAVConnection, connection: NWConnection) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !revoked, active.count < 8 else { return false }
        active[ObjectIdentifier(connection)] = handler
        return true
    }
    func unregister(_ connection: NWConnection) {
        lock.lock(); defer { lock.unlock() }
        active.removeValue(forKey: ObjectIdentifier(connection))
    }
    func revoke() {
        lock.lock()
        revoked = true
        let sessions = Array(active.values)
        active.removeAll()
        lock.unlock()
        sessions.forEach { $0.cancel() }
    }
}

/// A connection processes exactly one HTTP/1.1 request. PUT bodies stream to a
/// fresh hidden file; no write uses unbounded Data allocation or overwrites.
private final class LocalDAVConnection {
    private static let mutations = DispatchQueue(label: "com.ipa-signer.local-dav.mutations")
    private let connection: NWConnection
    private let directory: URL
    private let credentials: LocalDAVCredentials
    private let allowWrites: Bool
    private let gate: LocalDAVSessionGate
    private let queue = DispatchQueue(label: "com.ipa-signer.local-dav.connection")
    private var received = Data()
    private var fileHandle: FileHandle?
    private var requestTimeout: DispatchWorkItem?
    private var uploadHandle: FileHandle?
    private var uploadTemp: URL?
    private var uploadTarget: URL?
    private var uploadExpected: Int64 = 0
    private var uploadCount: Int64 = 0
    private var uploadInProgress = false

    init(connection: NWConnection, directory: URL, credentials: LocalDAVCredentials,
         allowWrites: Bool, gate: LocalDAVSessionGate) {
        self.connection = connection
        self.directory = directory
        self.credentials = credentials
        self.allowWrites = allowWrites
        self.gate = gate
    }

    func cancel() { connection.cancel() }

    deinit {
        try? uploadHandle?.close()
        if let temp = uploadTemp { try? FileManager.default.removeItem(at: temp) }
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .failed, .cancelled: self.gate.unregister(self.connection)
            default: break
            }
        }
        scheduleTimeout(seconds: 10)
        connection.start(queue: queue)
        receiveNext()
    }

    private func scheduleTimeout(seconds: Double) {
        requestTimeout?.cancel()
        let timeout = DispatchWorkItem { [weak self] in self?.connection.cancel() }
        requestTimeout = timeout
        queue.asyncAfter(deadline: .now() + seconds, execute: timeout)
    }

    private func receiveNext() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, complete, error in
            guard let self else { return }
            do {
                if self.uploadInProgress {
                    try self.consumeUpload(data ?? Data())
                    if self.uploadInProgress, (complete || error != nil) { self.connection.cancel() }
                    else if self.uploadInProgress { self.receiveNext() }
                    return
                }
                if let data, !data.isEmpty { self.received.append(data) }
                if let head = try LocalDAVProtocol.parseHead(self.received),
                   head.method == "PUT" {
                    self.requestTimeout?.cancel()
                    self.beginPut(head)
                    return
                }
                if let request = try LocalDAVProtocol.parse(self.received) {
                    self.requestTimeout?.cancel()
                    self.handle(request)
                    return
                }
                if self.received.count > LocalDAVProtocol.maximumHeaderBytes + LocalDAVProtocol.maximumBodyBytes {
                    self.send(status: 413, reason: "Payload Too Large", headers: [:], body: Data())
                    return
                }
            } catch LocalDAVProtocolError.headerTooLarge {
                self.send(status: 431, reason: "Request Header Fields Too Large", headers: [:], body: Data())
                return
            } catch LocalDAVProtocolError.bodyTooLarge {
                self.send(status: 413, reason: "Payload Too Large", headers: [:], body: Data())
                return
            } catch LocalDAVProtocolError.unsupportedTransferEncoding {
                self.send(status: 501, reason: "Not Implemented", headers: [:], body: Data())
                return
            } catch {
                self.send(status: 400, reason: "Bad Request", headers: [:], body: Data())
                return
            }
            if complete || error != nil { self.connection.cancel() }
            else { self.receiveNext() }
        }
    }

    private func authorized(_ headers: [String: String]) -> Bool {
        LocalDAVProtocol.authenticate(headers["authorization"],
                                      username: credentials.username, password: credentials.password)
    }

    private func challenge() {
        send(status: 401, reason: "Unauthorized",
             headers: ["WWW-Authenticate": "Basic realm=\"IPA Signer Local Share\", charset=\"UTF-8\""], body: Data())
    }

    private var allowHeader: String {
        allowWrites ? "OPTIONS, PROPFIND, GET, HEAD, PUT, MKCOL, MOVE, DELETE" :
                      "OPTIONS, PROPFIND, GET, HEAD"
    }

    private func handle(_ request: LocalDAVRequest) {
        guard authorized(request.headers) else { challenge(); return }
        if request.method == "OPTIONS" {
            send(status: 200, reason: "OK", headers: ["Allow": allowHeader, "DAV": "1"], body: Data())
            return
        }
        do {
            let resource = try LocalDAVProtocol.resource(for: request.target)
            switch request.method {
            case "PROPFIND":
                let depth = request.headers["depth"] ?? "1"
                guard depth == "0" || depth == "1" else {
                    send(status: 403, reason: "Forbidden", headers: [:], body: Data())
                    return
                }
                let body: Data
                switch resource {
                case .root:
                    body = LocalDAVProtocol.propfindXML(files: depth == "1" ? listFiles(in: directory) : [],
                                                        includeRoot: true)
                case .directory(let folder):
                    guard let folderURL = safeFolderURL(folder) else { send404(); return }
                    let encoded = Self.encode(folder)
                    body = LocalDAVProtocol.propfindXML(files: depth == "1" ? listFiles(in: folderURL) : [],
                         includeRoot: true, basePath: "/dav/\(encoded)/")
                case .file, .nestedFile:
                    guard let file = existingFileURL(resource), let record = fileRecord(at: file) else {
                        send404(); return
                    }
                    let prefix: String
                    switch resource {
                    case .nestedFile(let folder, _): prefix = "/dav/\(Self.encode(folder))/"
                    default: prefix = "/dav/"
                    }
                    body = LocalDAVProtocol.propfindXML(files: [record], includeRoot: false, basePath: prefix)
                }
                send(status: 207, reason: "Multi-Status",
                     headers: ["Content-Type": "application/xml; charset=utf-8", "DAV": "1"], body: body)
            case "GET", "HEAD":
                guard let file = existingFileURL(resource),
                      let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                      size >= 0 else { send404(); return }
                let headers = ["Content-Type": "application/octet-stream",
                               "Content-Length": String(size),
                               "Content-Disposition": "attachment", "Accept-Ranges": "none"]
                if request.method == "HEAD" {
                    send(status: 200, reason: "OK", headers: headers, body: Data(), preserveContentLength: true)
                } else { sendFile(file, size: Int64(size), headers: headers) }
            case "MKCOL":
                guard allowWrites else { writeDenied(); return }
                guard request.body.isEmpty, case .directory(let name) = resource,
                      LocalDAVProtocol.safeDirectoryName(name) else {
                    send(status: 400, reason: "Bad Request", headers: [:], body: Data()); return
                }
                let outcome = Self.mutations.sync { () -> Int in
                    switch LocalDAVAtomicFiles.mkdirChild(parent: directory, name: name) {
                    case .created: return 201
                    case .exists: return 405
                    default: return 409
                    }
                }
                send(status: outcome, reason: outcome == 201 ? "Created" : "Conflict", headers: [:], body: Data())
            case "MOVE":
                guard allowWrites else { writeDenied(); return }
                guard let sourceURL = existingFileURL(resource),
                      let host = request.headers["host"],
                      let destination = LocalDAVWritePolicy.validMove(
                        headers: request.headers, source: "http://\(host)\(request.target)"),
                      let targetResource = try? LocalDAVProtocol.resource(for: destination),
                      LocalDAVWritePolicy.sameDirectory(resource, targetResource),
                      let targetURL = destinationFileURL(targetResource) else {
                    send(status: 409, reason: "Conflict", headers: [:], body: Data()); return
                }
                let result = Self.mutations.sync { () -> Int in
                    switch LocalDAVAtomicFiles.rename(source: sourceURL, target: targetURL) {
                    case .created: return 201
                    case .exists: return 412
                    default: return 409
                    }
                }
                send(status: result, reason: result == 201 ? "Created" : "Conflict", headers: [:], body: Data())
            case "DELETE":
                guard allowWrites else { writeDenied(); return }
                guard let file = existingFileURL(resource) else { send404(); return }
                let deleted = Self.mutations.sync {
                    if case .created = LocalDAVAtomicFiles.deleteFile(file) { return true }
                    return false
                }
                send(status: deleted ? 204 : 409, reason: deleted ? "No Content" : "Conflict", headers: [:], body: Data())
            default:
                send(status: 405, reason: "Method Not Allowed", headers: ["Allow": allowHeader], body: Data())
            }
        } catch LocalDAVProtocolError.unsafePath { send404() }
        catch { send(status: 400, reason: "Bad Request", headers: [:], body: Data()) }
    }

    private static func encode(_ name: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        return name.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
    }

    private func send404() { send(status: 404, reason: "Not Found", headers: [:], body: Data()) }
    private func writeDenied() {
        send(status: 405, reason: "Method Not Allowed", headers: ["Allow": allowHeader], body: Data())
    }

    private func safeFolderURL(_ folder: String) -> URL? {
        guard LocalDAVProtocol.safeDirectoryName(folder) else { return nil }
        let url = directory.appendingPathComponent(folder, isDirectory: true)
        guard let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              vals.isDirectory == true, vals.isSymbolicLink != true else { return nil }
        return url
    }

    private func destinationFileURL(_ resource: LocalDAVResource) -> URL? {
        switch resource {
        case .file(let name):
            guard LocalDAVProtocol.safeFileName(name) else { return nil }
            return directory.appendingPathComponent(name, isDirectory: false)
        case .nestedFile(let folder, let name):
            guard LocalDAVProtocol.safeFileName(name), let parent = safeFolderURL(folder) else { return nil }
            return parent.appendingPathComponent(name, isDirectory: false)
        default: return nil
        }
    }

    private func existingFileURL(_ resource: LocalDAVResource) -> URL? {
        guard let url = destinationFileURL(resource),
              let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              vals.isRegularFile == true, vals.isSymbolicLink != true else { return nil }
        return url
    }

    private func fileRecord(at url: URL) -> LocalDAVFileRecord? {
        guard LocalDAVProtocol.safeFileName(url.lastPathComponent),
              let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey,
                                                          .contentModificationDateKey]),
              vals.isRegularFile == true, vals.isSymbolicLink != true,
              let size = vals.fileSize else { return nil }
        return LocalDAVFileRecord(name: url.lastPathComponent, size: Int64(size),
                                   modified: vals.contentModificationDate ?? Date(timeIntervalSince1970: 0))
    }

    private func listFiles(in base: URL) -> [LocalDAVFileRecord] {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: base, includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey,
              .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]) else { return [] }
        return urls.prefix(500).compactMap { url -> LocalDAVFileRecord? in
            if let record = fileRecord(at: url) { return record }
            guard base == directory, LocalDAVProtocol.safeDirectoryName(url.lastPathComponent),
                  let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey,
                                                               .contentModificationDateKey]),
                  vals.isDirectory == true, vals.isSymbolicLink != true else { return nil }
            return LocalDAVFileRecord(name: url.lastPathComponent, size: 0,
                    modified: vals.contentModificationDate ?? Date(timeIntervalSince1970: 0), directory: true)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func beginPut(_ head: LocalDAVRequestHead) {
        guard allowWrites else { writeDenied(); return }
        guard authorized(head.headers) else { challenge(); return }
        guard head.length != nil else {
            send(status: 411, reason: "Length Required", headers: [:], body: Data()); return
        }
        guard LocalDAVWritePolicy.validPut(headers: head.headers, length: head.length) else {
            send(status: 412, reason: "Precondition Failed", headers: [:], body: Data()); return
        }
        guard let resource = try? LocalDAVProtocol.resource(for: head.target),
              let dest = destinationFileURL(resource) else { send404(); return }
        guard let length = head.length else { send(status: 411, reason: "Length Required", headers: [:], body: Data()); return }
        let temp = dest.deletingLastPathComponent().appendingPathComponent(".upload-" + UUID().uuidString)
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { send(status: 507, reason: "Insufficient Storage", headers: [:], body: Data()); return }
        uploadHandle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        uploadTemp = temp
        uploadTarget = dest
        uploadExpected = length
        uploadCount = 0
        uploadInProgress = true
        let initial = received.subdata(in: head.headerBytes..<received.count)
        received.removeAll(keepingCapacity: false)
        scheduleTimeout(seconds: 10 * 60)
        do {
            try consumeUpload(initial)
            if uploadInProgress {
                if head.headers["expect"]?.lowercased() == "100-continue" {
                    connection.send(content: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8),
                                    completion: .contentProcessed { [weak self] error in
                        guard let self else { return }
                        if error != nil { self.connection.cancel() }
                        else { self.receiveNext() }
                    })
                } else { receiveNext() }
            }
        } catch {
            abortUpload()
            send(status: 400, reason: "Bad Request", headers: [:], body: Data())
        }
    }

    private func consumeUpload(_ payload: Data) throws {
        guard uploadInProgress, let handle = uploadHandle else { return }
        let incoming = Int64(payload.count)
        guard incoming <= uploadExpected - uploadCount else { throw LocalDAVProtocolError.bodyTooLarge }
        if !payload.isEmpty { try handle.write(contentsOf: payload) }
        uploadCount += incoming
        if uploadCount == uploadExpected {
            try handle.close()
            uploadHandle = nil
            guard let temp = uploadTemp, let dest = uploadTarget else { throw LocalDAVProtocolError.malformed }
            let result = Self.mutations.sync { () -> Int in
                switch LocalDAVAtomicFiles.publish(temp: temp, target: dest) {
                case .created: return 201
                case .exists: return 412
                default: return 507
                }
            }
            abortUpload()
            send(status: result, reason: result == 201 ? "Created" : "Precondition Failed",
                 headers: [:], body: Data())
        }
    }

    private func abortUpload() {
        try? uploadHandle?.close()
        uploadHandle = nil
        if let temp = uploadTemp { try? FileManager.default.removeItem(at: temp) }
        uploadTemp = nil
        uploadTarget = nil
        uploadInProgress = false
    }

    private func responseHeader(status: Int, reason: String, headers: [String: String], bodyLength: Int64) -> Data {
        var values = headers
        values["Content-Length"] = String(max(0, bodyLength))
        values["Connection"] = "close"
        values["Cache-Control"] = "no-store"
        values["X-Content-Type-Options"] = "nosniff"
        values["Server"] = "IPA-Signer-LocalDAV"
        let lines = values.keys.sorted().compactMap { key -> String? in
            guard let value = values[key], !value.contains("\r"), !value.contains("\n") else { return nil }
            return "\(key): \(value)"
        }
        return Data((["HTTP/1.1 \(status) \(reason)"] + lines + ["", ""]).joined(separator: "\r\n").utf8)
    }

    private func send(status: Int, reason: String, headers: [String: String], body: Data,
                      preserveContentLength: Bool = false) {
        let length: Int64
        if preserveContentLength, let raw = headers["Content-Length"], let parsed = Int64(raw) { length = parsed }
        else { length = Int64(body.count) }
        let header = responseHeader(status: status, reason: reason, headers: headers, bodyLength: length)
        var payload = header
        payload.append(body)
        connection.send(content: payload, completion: .contentProcessed { [weak self] _ in
            self?.connection.cancel()
        })
    }

    private func sendFile(_ url: URL, size: Int64, headers: [String: String]) {
        let header = responseHeader(status: 200, reason: "OK", headers: headers, bodyLength: size)
        connection.send(content: header, completion: .contentProcessed { [weak self] error in
            guard let self, error == nil else { self?.connection.cancel(); return }
            do {
                self.fileHandle = try FileHandle(forReadingFrom: url)
                self.streamNextChunk()
            } catch { self.connection.cancel() }
        })
    }

    private func streamNextChunk() {
        guard let handle = fileHandle else { connection.cancel(); return }
        do {
            let chunk = try handle.read(upToCount: 256 * 1024) ?? Data()
            if chunk.isEmpty {
                try? handle.close()
                fileHandle = nil
                connection.cancel()
                return
            }
            connection.send(content: chunk, completion: .contentProcessed { [weak self] error in
                guard let self else { return }
                if error != nil {
                    try? self.fileHandle?.close()
                    self.fileHandle = nil
                    self.connection.cancel()
                } else { self.streamNextChunk() }
            })
        } catch {
            try? handle.close()
            fileHandle = nil
            connection.cancel()
        }
    }
}

@MainActor
final class LocalDAVServerController: ObservableObject {
    @Published private(set) var isRunning = false
    @Published private(set) var status = "Stopped"
    @Published private(set) var shareURL: String?
    @Published private(set) var username = ""
    @Published private(set) var password = ""
    @Published private(set) var activePort: UInt16?
    @Published private(set) var writeEnabled = false

    private let directory: URL
    private var listener: NWListener?
    private var expiryTask: Task<Void, Never>?
    private var sessionID: UUID?
    private var accessGate: LocalDAVSessionGate?

    init(directory: URL) { self.directory = directory }

    func start(portText: String, allowWrites: Bool = false) {
        guard listener == nil else { return }
        guard let portValue = UInt16(portText), (1024...65535).contains(portValue),
              let port = NWEndpoint.Port(rawValue: portValue) else {
            status = LocalDAVServerError.invalidPort.localizedDescription
            return
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            status = LocalDAVServerError.directoryUnavailable.localizedDescription
            return
        }
        do {
            let credentials = try LocalDAVCredentials.generate()
            let gate = LocalDAVSessionGate()
            let parameters = NWParameters.tcp
            parameters.requiredInterfaceType = .wifi
            let newListener = try NWListener(using: parameters, on: port)
            newListener.service = NWListener.Service(
                name: "IPA-Signer",
                type: "_http._tcp",
                domain: nil,
                txtRecord: NWTXTRecord(["app": "ipa-signer", "protocol": "webdav", "path": "/dav/",
                                         "mode": allowWrites ? "read-write" : "read-only"])
            )
            newListener.stateUpdateHandler = { [weak self, weak newListener] state in
                Task { @MainActor in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        self.isRunning = true
                        self.status = allowWrites ? "Running on Wi-Fi; write session approved" :
                                                     "Running on Wi-Fi; read-only"
                        self.activePort = newListener?.port?.rawValue ?? portValue
                        if let ip = Self.wifiIPv4Address(), let activePort = self.activePort {
                            self.shareURL = "http://\(ip):\(activePort)/dav/"
                        } else {
                            self.shareURL = nil
                        }
                        self.scheduleExpiry()
                    case .failed(let error):
                        self.status = "Listener failed: \(error.localizedDescription)"
                        self.stop(clearStatus: false)
                    case .cancelled:
                        self.isRunning = false
                    default:
                        break
                    }
                }
            }
            newListener.newConnectionHandler = { [directory, credentials, gate, allowWrites] connection in
                let handler = LocalDAVConnection(connection: connection, directory: directory,
                                                 credentials: credentials, allowWrites: allowWrites, gate: gate)
                guard gate.register(handler, connection: connection) else { connection.cancel(); return }
                handler.start()
            }
            listener = newListener
            accessGate = gate
            writeEnabled = allowWrites
            username = credentials.username
            password = credentials.password
            status = "Starting; waiting for Wi-Fi"
            newListener.start(queue: DispatchQueue.global(qos: .userInitiated))
        } catch {
            status = error.localizedDescription
            stop(clearStatus: false)
        }
    }

    func stop(clearStatus: Bool = true) {
        expiryTask?.cancel()
        expiryTask = nil
        sessionID = nil
        listener?.cancel()
        listener = nil
        accessGate?.revoke() // Stop live transfers when sharing ends or app backgrounds.
        accessGate = nil
        writeEnabled = false
        isRunning = false
        shareURL = nil
        username = ""
        password = ""
        activePort = nil
        if clearStatus { status = "Stopped" }
    }

    private func scheduleExpiry() {
        expiryTask?.cancel()
        let id = UUID()
        sessionID = id
        expiryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 15 * 60 * 1_000_000_000)
            guard !Task.isCancelled, let self, self.sessionID == id else { return }
            self.stop(clearStatus: false)
            self.status = "Stopped automatically after 15 minutes"
        }
    }

    private static func wifiIPv4Address() -> String? {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return nil }
        defer { freeifaddrs(head) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let item = cursor {
            let value = item.pointee
            if String(cString: value.ifa_name) == "en0",
               let address = value.ifa_addr,
               address.pointee.sa_family == UInt8(AF_INET) {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let result = getnameinfo(address, socklen_t(address.pointee.sa_len),
                                         &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
                if result == 0 { return String(cString: host) }
            }
            cursor = value.ifa_next
        }
        return nil
    }
}

struct LocalDAVPeer: Identifiable, Hashable {
    let name: String
    let type: String
    let domain: String
    var id: String { "\(name)|\(type)|\(domain)" }
}

/// Bonjour resolves a peer on the user's device. TXT records never carry
/// usernames/passwords; resolved endpoints are restricted to private IPv4.
@MainActor
private final class LocalDAVPeerResolver: NSObject, NetServiceDelegate {
    private var service: NetService?
    private let completed: (Result<URL, Error>) -> Void

    init(peer: LocalDAVPeer, completed: @escaping (Result<URL, Error>) -> Void) {
        self.completed = completed
        super.init()
        let service = NetService(domain: peer.domain, type: peer.type, name: peer.name)
        self.service = service
        service.delegate = self
        service.resolve(withTimeout: 6)
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        guard (1024...65535).contains(sender.port) else { fail(); return }
        for item in sender.addresses ?? [] {
            let host: String? = item.withUnsafeBytes { bytes in
                guard bytes.count >= MemoryLayout<sockaddr_in>.size,
                      let base = bytes.baseAddress else { return nil }
                let addr = base.assumingMemoryBound(to: sockaddr.self)
                guard addr.pointee.sa_family == sa_family_t(AF_INET) else { return nil }
                var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                guard getnameinfo(addr, socklen_t(MemoryLayout<sockaddr_in>.size),
                                  &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0 else { return nil }
                return String(cString: buffer)
            }
            guard let host, let root = URL(string: "http://\(host):\(sender.port)/dav/"),
                  LocalDAVHTTPPolicy.isAllowedRoot(root) else { continue }
            service?.stop(); service = nil
            completed(.success(root))
            return
        }
        fail()
    }

    func netService(_ sender: NetService, didNotResolve errorDict: [String : NSNumber]) { fail() }

    func stop() { service?.stop(); service = nil }

    private func fail() {
        stop()
        completed(.failure(DAVError.invalidAddress))
    }
}

@MainActor
final class LocalDAVDiscoveryController: ObservableObject {
    @Published private(set) var peers: [LocalDAVPeer] = []
    @Published private(set) var status = "Not scanning"
    @Published private(set) var resolvedURL: URL?
    @Published private(set) var connectStatus = ""
    private var browser: NWBrowser?
    private var resolver: LocalDAVPeerResolver?

    func start() {
        resolver?.stop(); resolver = nil
        resolvedURL = nil
        connectStatus = ""
        browser?.cancel()
        browser = nil
        peers = []
        let newBrowser = NWBrowser(for: .bonjourWithTXTRecord(type: "_http._tcp", domain: nil), using: .tcp)
        newBrowser.browseResultsChangedHandler = { [weak self] results, _ in
            let found = results.compactMap { result -> LocalDAVPeer? in
                guard case let .service(name, type, domain, _) = result.endpoint,
                      case let .bonjour(txtRecord) = result.metadata,
                      txtRecord["app"] == "ipa-signer",
                      txtRecord["protocol"] == "webdav" else { return nil }
                return LocalDAVPeer(name: name, type: type, domain: domain)
            }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            Task { @MainActor in self?.peers = found }
        }
        newBrowser.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                switch state {
                case .ready: self?.status = "Scanning local network"
                case .failed(let error): self?.status = "Discovery failed: \(error.localizedDescription)"
                case .cancelled: self?.status = "Not scanning"
                default: break
                }
            }
        }
        browser = newBrowser
        status = "Starting discovery"
        newBrowser.start(queue: DispatchQueue.main)
    }

    func resolve(peer: LocalDAVPeer) {
        guard peers.contains(peer) else { return }
        resolver?.stop()
        resolvedURL = nil
        connectStatus = "正在解析设备的局域网地址"
        resolver = LocalDAVPeerResolver(peer: peer) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let url):
                self.resolvedURL = url
                self.connectStatus = "地址已解析；需在对方设备获取临时用户名和密码"
            case .failure:
                self.connectStatus = "无法解析可信私有 IPv4 地址；请确认设备处于同一 Wi-Fi"
            }
        }
    }

    func stop() {
        resolver?.stop(); resolver = nil
        browser?.cancel()
        browser = nil
        peers = []
        status = "Not scanning"
    }
}

struct LocalDAVShareView: View {
    @ObservedObject var server: LocalDAVServerController
    @ObservedObject var discovery: LocalDAVDiscoveryController
    @Environment(\.scenePhase) private var scenePhase
    @State private var portText = "8765"
    @State private var showPassword = false
    @State private var requestWrite = false
    @State private var confirmWrite = false
    @State private var showPeer = false

    var body: some View {
        Form {
            Section("本机 WebDAV 分享") {
                Text("只访问 IPA Signer 文件库。仅绑定 Wi-Fi、前台运行、15 分钟自动关闭。默认只读。")
                    .font(.footnote).foregroundStyle(.secondary)
                if server.isRunning {
                    LabeledContent("状态", value: server.writeEnabled ? "运行中 · 允许写入" : "运行中 · 只读")
                    if let url = server.shareURL { ShareLink(item: url) { Label(url, systemImage: "square.and.arrow.up") } }
                    else { Text("已启动 Bonjour 服务；未能读取 Wi-Fi IPv4 地址。可在同一网络中扫描 IPA-Signer 服务。") }
                    LabeledContent("用户名", value: server.username)
                    HStack {
                        Text("密码")
                        Spacer()
                        Group {
                            if showPassword { Text(server.password).textSelection(.enabled) }
                            else { Text(String(repeating: "•", count: min(server.password.count, 24))) }
                        }.font(.system(.body, design: .monospaced))
                        Button(signerTitle: showPassword ? "隐藏" : "显示") { showPassword.toggle() }
                            .font(.caption)
                    }
                    Button(signerTitle: "停止分享", role: .destructive) { server.stop() }
                } else {
                    TextField("端口", text: $portText).keyboardType(.numberPad)
                    Toggle("允许写入（默认关闭）", isOn: $requestWrite)
                    Button(signerTitle: requestWrite ? "启动写入分享" : "启动只读分享") {
                        if requestWrite { confirmWrite = true }
                        else { server.start(portText: portText, allowWrites: false) }
                    }
                }
                Text(server.status).font(.caption).foregroundStyle(.secondary)
                Text("HTTP Basic 凭据明文传输；仅用于可信私人 Wi-Fi。写入仅限通过 Content-Length 上传新文件、同目录重命名、创建一级文件夹、删除文件。拒绝覆盖，不支持分块编码或递归删除。")
                    .font(.caption).foregroundStyle(.orange)
            }
            Section("附近 IPA Signer 设备") {
                Text("选择设备后自动解析地址并打开 WebDAV；用户名及密码仍需从对方分享页取得，不通过 Bonjour 广播。")
                    .font(.footnote).foregroundStyle(.secondary)
                HStack {
                    Text(discovery.status).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button(signerTitle: discovery.peers.isEmpty ? "扫描" : "重新扫描") { discovery.start() }
                    Button(signerTitle: "停止") { discovery.stop() }.disabled(discovery.peers.isEmpty && discovery.status == "Not scanning")
                }
                if discovery.peers.isEmpty {
                    Text("尚未发现已广播 WebDAV 服务的设备。设备需要在同一 Wi-Fi 网络并开启局域网分享。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                ForEach(discovery.peers) { peer in
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(peer.name).font(.body)
                            Text("\(peer.type) · \(peer.domain)").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(signerTitle: "连接") { discovery.resolve(peer: peer) }
                    }
                }
                if !discovery.connectStatus.isEmpty {
                    Text(discovery.connectStatus).font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("局域网共享")
        .confirmationDialog("确认允许局域网写入？", isPresented: $confirmWrite) {
            Button("确认开启写入") { server.start(portText: portText, allowWrites: true) }
            Button("取消", role: .cancel) { }
        } message: {
            Text("HTTP 不加密。连接设备持有临时密码后可上传、删除及重命名文件；15 分钟自动关闭。")
        }
        .navigationDestination(isPresented: $showPeer) {
            if let url = discovery.resolvedURL { WebDAVView(initialRoot: url) }
        }
        .onChange(of: discovery.resolvedURL) { value in
            if value != nil { showPeer = true }
        }
        .onChange(of: scenePhase) { phase in
            if phase == .background {
                server.stop()
                discovery.stop()
            }
        }
        .onDisappear {
            server.stop()
            discovery.stop()
        }
    }
}
