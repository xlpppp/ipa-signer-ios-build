import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// Independent implementation of the public Anisette V3 wire messages.
// The Apple provisioning/authentication caller remains a separate component.
// Never send Apple credentials, Apple session cookies or 2FA codes to this service.
struct AnisetteV3ClientInfo: Decodable {
    let client_info: String
    let user_agent: String
}
struct AnisetteV3Identity {
    let origin: URL
    let identifier: Data
    let adiPB: Data
}
struct AnisetteV3Headers: Decodable {
    let result: String
    let otp: String
    let machine: String
    let routing: String
    enum CodingKeys: String, CodingKey {
        case result, otp = "X-Apple-I-MD", machine = "X-Apple-I-MD-M", routing = "X-Apple-I-MD-RINFO"
    }
}
enum AnisetteV3Error: LocalizedError {
    case invalidEndpoint, invalidMessage, rejected, identityMismatch
    var errorDescription: String? { "Anisette V3 请求未完成，请检查服务器及账户配置。" }
}
@MainActor protocol AnisetteAppleProvisioner: AnyObject {
    func start(info: AnisetteV3ClientInfo, identifier: Data) async throws -> Data
    func finish(info: AnisetteV3ClientInfo, identifier: Data, cpim: Data) async throws -> (ptm: Data, tk: Data)
}
private final class AnisetteNoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}
@MainActor final class AnisetteV3Transport {
    private let origin: URL
    private let session: URLSession
    private var working = false
    private var provisionSocket: URLSessionWebSocketTask?
    private var provisionIdentifier: Data?
    private var provisionSession: UInt32?
    private var provisionTimeout: Task<Void, Never>?
    init(endpoint: AnisetteEndpoint) throws {
        origin = try AnisetteEndpoint.custom(name: endpoint.name, address: endpoint.url.absoluteString).url
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false; config.httpCookieAcceptPolicy = .never
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 30; config.timeoutIntervalForResource = 120
        session = URLSession(configuration: config, delegate: AnisetteNoRedirect(), delegateQueue: nil)
    }
    deinit { session.invalidateAndCancel() }
    private func request<T: Decodable>(_ path: String, body: [String:String]? = nil) async throws -> T {
        guard let target = URL(string: path, relativeTo: origin)?.absoluteURL else { throw AnisetteV3Error.invalidEndpoint }
        var req = URLRequest(url: target); req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body { req.httpMethod = "POST"; req.httpBody = try JSONEncoder().encode(body); req.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url == target, data.count <= 1024*1024 else { throw AnisetteV3Error.rejected }
        return try JSONDecoder().decode(T.self, from: data)
    }
    func clientInfo() async throws -> AnisetteV3ClientInfo {
        let value: AnisetteV3ClientInfo = try await request("/v3/client_info")
        guard validHeader(value.client_info), validHeader(value.user_agent) else { throw AnisetteV3Error.invalidMessage }
        return value
    }
    func headers(identity: AnisetteV3Identity) async throws -> AnisetteV3Headers {
        guard !working, identity.origin == origin, identity.identifier.count == 16,
              !identity.adiPB.isEmpty, identity.adiPB.count <= 512*1024 else { throw AnisetteV3Error.identityMismatch }
        working = true; defer { working = false }
        let value: AnisetteV3Headers = try await request("/v3/get_headers", body: ["identifier":identity.identifier.base64EncodedString(),"adi_pb":identity.adiPB.base64EncodedString()])
        guard value.result == "Headers", validHeader(value.otp), validHeader(value.machine), validHeader(value.routing),
              Data(base64Encoded:value.otp) != nil, Data(base64Encoded:value.machine) != nil else { throw AnisetteV3Error.invalidMessage }
        return value
    }
    // Split exchange for AnisetteKit's Apple-side provider. An identifier is
    // always 16 bytes encoded as base64, as required by the V3 server.
    func begin(identifier: Data, spim: Data) async throws -> (cpim: Data, session: UInt32) {
        guard !working, identifier.count == 16 else { throw AnisetteV3Error.identityMismatch }
        let encodedSPIM = try encode(spim)
        guard var parts = URLComponents(url: origin, resolvingAgainstBaseURL: false) else { throw AnisetteV3Error.invalidEndpoint }
        parts.scheme = "wss"; parts.path = "/v3/provisioning_session"
        guard let url = parts.url else { throw AnisetteV3Error.invalidEndpoint }
        working = true
        let socket = session.webSocketTask(with: url); socket.maximumMessageSize = 1024*1024
        let token = UInt32.random(in: 1...UInt32.max)
        provisionSocket = socket; provisionIdentifier = identifier; provisionSession = token
        socket.resume()
        provisionTimeout = Task {
            try? await Task.sleep(nanoseconds: 120_000_000_000)
            if !Task.isCancelled { socket.cancel(with: .goingAway, reason: nil) }
        }
        do {
            return try await withTaskCancellationHandler(operation: {
                _ = try await receive(socket, expected: "GiveIdentifier")
                try await send(socket, ["identifier":identifier.base64EncodedString()])
                _ = try await receive(socket, expected: "GiveStartProvisioningData")
                try await send(socket, ["spim":encodedSPIM])
                let result = try await receive(socket, expected: "GiveEndProvisioningData")
                return (try decode(result["cpim"]), token)
            }, onCancel: { socket.cancel(with: .goingAway, reason: nil) })
        } catch { cancelProvision(); throw error }
    }
    func finish(identifier: Data, token: UInt32, ptm: Data, tk: Data) async throws -> AnisetteV3Identity {
        guard working, identifier == provisionIdentifier, token == provisionSession, let socket = provisionSocket else { throw AnisetteV3Error.identityMismatch }
        defer { cancelProvision() }
        return try await withTaskCancellationHandler(operation: {
            try await send(socket, ["ptm":try encode(ptm),"tk":try encode(tk)])
            let receipt = try await receive(socket, expected: "ProvisioningSuccess")
            return AnisetteV3Identity(origin: origin, identifier: identifier, adiPB: try decode(receipt["adi_pb"]))
        }, onCancel: { socket.cancel(with: .goingAway, reason: nil) })
    }
    func cancelProvision() {
        provisionTimeout?.cancel(); provisionTimeout = nil
        provisionSocket?.cancel(with: .goingAway, reason: nil); provisionSocket = nil
        provisionIdentifier = nil; provisionSession = nil; working = false
    }
    func provision(identifier: Data, apple: AnisetteAppleProvisioner) async throws -> AnisetteV3Identity {
        let info = try await clientInfo()
        let spim = try await apple.start(info: info, identifier: identifier)
        let start = try await begin(identifier: identifier, spim: spim)
        defer { cancelProvision() }
        let end = try await apple.finish(info: info, identifier: identifier, cpim: start.cpim)
        return try await finish(identifier: identifier, token: start.session, ptm: end.ptm, tk: end.tk)
    }
    private func validHeader(_ v: String) -> Bool { !v.isEmpty && v.utf8.count <= 4096 && v.utf8.allSatisfy { (32...126).contains($0) } }
    private func encode(_ d: Data) throws -> String { guard !d.isEmpty, d.count <= 512*1024 else { throw AnisetteV3Error.invalidMessage }; return d.base64EncodedString() }
    private func decode(_ s: String?) throws -> Data { guard let s, s.utf8.count <= 700_000, let d = Data(base64Encoded:s), !d.isEmpty, d.count <= 512*1024 else { throw AnisetteV3Error.invalidMessage }; return d }
    private func send(_ socket: URLSessionWebSocketTask, _ value: [String:String]) async throws {
        let d = try JSONEncoder().encode(value); guard let text = String(data:d,encoding:.utf8), d.count <= 1024*1024 else { throw AnisetteV3Error.invalidMessage }
        try await socket.send(.string(text))
    }
    private func receive(_ socket: URLSessionWebSocketTask, expected: String) async throws -> [String:String] {
        let message = try await socket.receive()
        let data: Data
        switch message { case .string(let text): data = Data(text.utf8); case .data(let value): data = value; @unknown default: throw AnisetteV3Error.invalidMessage }
        guard data.count <= 1024*1024 else { throw AnisetteV3Error.invalidMessage }
        let result = try JSONDecoder().decode([String:String].self,from:data)
        guard result["result"] == expected else { throw AnisetteV3Error.rejected }; return result
    }
}
