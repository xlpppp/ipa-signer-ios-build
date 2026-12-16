import Foundation

/// Directory-boundary HTTPS URL policy. Paths are decoded twice before scope
/// comparison so encoded separators and double-encoded dot segments cannot
/// widen the credential/remote-file scope on a server that decodes repeatedly.
enum URLScope {
    static func normalizedPath(_ url: URL) -> String? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        var path = components.percentEncodedPath
        guard path.hasPrefix("/"), path.utf8.count <= 4096,
              !path.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else { return nil }
        for _ in 0..<2 {
            guard let decoded = path.removingPercentEncoding else { return nil }
            path = decoded
        }
        guard path.hasPrefix("/"), !path.contains("\\"),
              !path.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else { return nil }
        var segments = path.split(separator: "/", omittingEmptySubsequences: false)
        if path.hasSuffix("/") { segments = Array(segments.dropLast()) }
        guard segments.dropFirst().allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }
        return "/" + segments.dropFirst().joined(separator: "/")
    }

    static func contains(root: URL, candidate: URL) -> Bool {
        guard root.scheme?.lowercased() == "https", candidate.scheme?.lowercased() == "https",
              root.host?.lowercased() == candidate.host?.lowercased(),
              (root.port ?? 443) == (candidate.port ?? 443),
              root.user == nil, root.password == nil,
              candidate.user == nil, candidate.password == nil,
              root.query == nil, root.fragment == nil,
              candidate.query == nil, candidate.fragment == nil,
              let rootPath = normalizedPath(root),
              let targetPath = normalizedPath(candidate) else { return false }
        if rootPath == "/" { return true }
        return targetPath == rootPath || targetPath.hasPrefix(rootPath + "/")
    }
}
