import Foundation

/// Explicitly opt-in HTTP scope for the read-only local WebDAV share only.
/// Public addresses, DNS names, loopback and non-private IPv4 ranges are rejected.
enum LocalDAVHTTPPolicy {
    static func isAllowedRoot(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "http",
              let host = url.host, isPrivateIPv4(host),
              let port = url.port, (1024...65535).contains(port),
              url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil,
              URLScope.normalizedPath(url) != nil else { return false }
        return true
    }

    static func contains(root: URL, candidate: URL) -> Bool {
        guard isAllowedRoot(root), candidate.scheme?.lowercased() == "http",
              candidate.host?.lowercased() == root.host?.lowercased(),
              candidate.port == root.port,
              candidate.user == nil, candidate.password == nil,
              candidate.query == nil, candidate.fragment == nil,
              let rootPath = URLScope.normalizedPath(root),
              let candidatePath = URLScope.normalizedPath(candidate) else { return false }
        if rootPath == "/" { return true }
        return candidatePath == rootPath || candidatePath.hasPrefix(rootPath + "/")
    }

    private static func isPrivateIPv4(_ host: String) -> Bool {
        let pieces = host.split(separator: ".", omittingEmptySubsequences: false)
        guard pieces.count == 4 else { return false }
        let values = pieces.compactMap { Int($0) }
        guard values.count == 4, values.allSatisfy({ (0...255).contains($0) }) else { return false }
        let a = values[0]
        let b = values[1]
        return a == 10 ||
            (a == 172 && (16...31).contains(b)) ||
            (a == 192 && b == 168) ||
            (a == 169 && b == 254)
    }
}
