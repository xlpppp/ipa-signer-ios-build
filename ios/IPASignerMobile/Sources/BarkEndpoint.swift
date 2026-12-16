import Foundation

/// Bark's copied device URL is secret. Convert its final key segment to a V2
/// /push endpoint; do not put the device key in an HTTP request URL or logs.
struct BarkEndpoint {
    let endpoint: String
    let deviceKey: String
    enum Failure: LocalizedError {
        case invalid
        var errorDescription: String? { "请输入完整 HTTPS Bark 地址（包含设备 Key，不含消息内容或查询参数）。" }
    }
    static func parse(_ address: String) throws -> BarkEndpoint {
        let value = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.utf8.count <= 2048, var components = URLComponents(string: value),
              components.scheme?.lowercased() == "https", let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil, components.query == nil, components.fragment == nil,
              !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || CharacterSet.whitespacesAndNewlines.contains($0) }) else { throw Failure.invalid }
        var parts = components.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.first == "" else { throw Failure.invalid }
        if parts.last == "" { parts.removeLast() }
        guard parts.count >= 2, let key = parts.last,
              key.range(of: "^[A-Za-z0-9_-]{1,256}$", options: .regularExpression) != nil,
              !["push", "ping", "healthz", "info", "register"].contains(key.lowercased()),
              parts.dropFirst().allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("%") }) else { throw Failure.invalid }
        parts[parts.count - 1] = "push"
        components.percentEncodedPath = parts.joined(separator: "/")
        guard let url = components.url else { throw Failure.invalid }
        return BarkEndpoint(endpoint: url.absoluteString, deviceKey: key)
    }
    static func fullAddress(endpoint: String, key: String) -> String? {
        guard var url = URLComponents(string: endpoint), url.path.hasSuffix("/push"),
              key.range(of: "^[A-Za-z0-9_-]{1,256}$", options: .regularExpression) != nil else { return nil }
        url.percentEncodedPath = String(url.percentEncodedPath.dropLast(4)) + key
        return url.url?.absoluteString
    }
}
