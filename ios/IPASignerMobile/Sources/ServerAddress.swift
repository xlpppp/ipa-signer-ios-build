import Foundation

/// A server address is a public HTTPS origin, never an API token or credential.
/// Keeping the address user-configurable avoids embedding production infrastructure in a build.
enum ServerAddress {
    static func normalized(_ input: String) -> URL? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let parts = URLComponents(string: trimmed),
              parts.scheme?.lowercased() == "https",
              let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty || parts.path == "/"
        else { return nil }

        var sanitized = URLComponents()
        sanitized.scheme = "https"
        sanitized.host = host.lowercased()
        sanitized.port = parts.port
        sanitized.path = "/"
        return sanitized.url
    }

    static func sameOrigin(_ candidate: URL, as base: URL) -> Bool {
        guard candidate.scheme?.lowercased() == "https",
              base.scheme?.lowercased() == "https",
              candidate.user == nil, candidate.password == nil
        else { return false }
        return candidate.host?.lowercased() == base.host?.lowercased()
            && (candidate.port ?? 443) == (base.port ?? 443)
    }

    /// Only a manifest hosted on the configured server may be handed to iOS OTA.
    static func trustedInstallURL(_ url: URL, server: URL) -> Bool {
        guard url.scheme?.lowercased() == "itms-services",
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let query = parts.queryItems,
              query.count == 2,
              query.first(where: { $0.name == "action" })?.value == "download-manifest",
              let raw = query.first(where: { $0.name == "url" })?.value,
              let manifest = URL(string: raw)
        else { return false }
        return sameOrigin(manifest, as: server) && manifest.path.lowercased().hasSuffix(".plist")
    }
}
