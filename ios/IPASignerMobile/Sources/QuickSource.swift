import Foundation
import SwiftUI

/// Source shortcuts are device-local bookmarks. Never save authentication URLs,
/// Apple ID credentials, developer certificates, or server sessions here.
enum QuickSourceKind: String, Codable, CaseIterable, Identifiable {
    case github = "GitHub Releases"
    case direct = "HTTPS 直链"
    case openList = "OpenList"
    case apt = "APT / 越狱源"
    case testFlight = "TestFlight 收藏"

    var id: String { rawValue }
    var icon: String {
        switch self {
        case .github: return "chevron.left.forwardslash.chevron.right"
        case .direct: return "link"
        case .openList: return "folder"
        case .apt: return "shippingbox"
        case .testFlight: return "airplane"
        }
    }
}

struct QuickSource: Codable, Identifiable, Equatable {
    var id: UUID
    var title: String
    var kind: QuickSourceKind
    var address: String
    var createdAt: Date

    var url: URL? { QuickSourceAddress.normalized(address, kind: kind) }
}

enum QuickSourceAddress {
    static func normalized(_ input: String, kind: QuickSourceKind) -> URL? {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.count <= 2048,
              let parts = URLComponents(string: value),
              parts.scheme?.lowercased() == "https",
              let host = parts.host?.lowercased(), !host.isEmpty,
              parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil,
              let result = parts.url
        else { return nil }
        if kind == .testFlight {
            guard host == "testflight.apple.com", parts.port == nil else { return nil }
            let segments = parts.path.split(separator: "/").map(String.init)
            guard segments.count == 2, segments[0] == "join",
                  segments[1].range(of: "^[A-Za-z0-9]{4,32}$", options: .regularExpression) != nil else { return nil }
        }
        if kind == .github {
            guard host == "github.com", parts.port == nil else { return nil }
            let segments = parts.path.split(separator: "/").map(String.init)
            guard segments.count == 2,
                  segments.allSatisfy({ $0.range(of: "^[A-Za-z0-9._-]+$", options: .regularExpression) != nil }),
                  !segments.contains("."), !segments.contains("..")
            else { return nil }
        }
        return result
    }

    static func githubAPIURL(for source: QuickSource) -> URL? {
        guard source.kind == .github,
              let url = source.url else { return nil }
        let segments = url.path.split(separator: "/").map(String.init)
        guard segments.count == 2 else { return nil }
        var parts = URLComponents()
        parts.scheme = "https"
        parts.host = "api.github.com"
        parts.path = "/repos/\(segments[0])/\(segments[1])/releases/latest"
        return parts.url
    }

    static func approvedReleaseAsset(_ input: String) -> URL? {
        guard let url = URL(string: input), url.scheme?.lowercased() == "https",
              url.user == nil, url.password == nil,
              url.host?.lowercased() == "github.com" else { return nil }
        return url
    }
}

@MainActor
final class QuickSourceStore: ObservableObject {
    @Published private(set) var sources: [QuickSource] = []
    private let key = "ipaSigner.quickSources.v1"
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: key),
           let decoded = try? JSONDecoder().decode([QuickSource].self, from: data) {
            sources = decoded.filter { $0.url != nil }
        }
    }

    @discardableResult
    func add(title: String, kind: QuickSourceKind, address: String) -> Bool {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty, cleanTitle.count <= 80,
              !cleanTitle.contains("\n"),
              let validURL = QuickSourceAddress.normalized(address, kind: kind),
              !sources.contains(where: { $0.kind == kind && $0.address == validURL.absoluteString })
        else { return false }
        sources.insert(QuickSource(id: UUID(), title: cleanTitle, kind: kind,
                                   address: validURL.absoluteString, createdAt: Date()), at: 0)
        save()
        return true
    }

    func remove(at offsets: IndexSet) {
        let removed = offsets.map { sources[$0] }
        for source in removed where source.kind == .apt {
            // A source's Basic credentials are keyed by its stable UUID in Keychain.
            // Deleting the bookmark also deletes its credentials; no orphaned secrets.
            try? APTRepositoryCredentialVault.remove(sourceID: source.id)
        }
        sources.remove(atOffsets: offsets)
        save()
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(sources) else { return }
        defaults.set(data, forKey: key)
    }
}

struct GitHubRelease: Decodable {
    let tag_name: String
    let name: String?
    let assets: [Asset]

    struct Asset: Decodable, Identifiable {
        let id: Int
        let name: String
        let size: Int64
        let browser_download_url: String
        var approvedURL: URL? { QuickSourceAddress.approvedReleaseAsset(browser_download_url) }
    }
}

enum QuickSourceRequestError: LocalizedError {
    case unavailable
    case invalidResponse
    var errorDescription: String? {
        switch self {
        case .unavailable: return "无法连接 GitHub，请稍后重试或使用浏览器打开来源。"
        case .invalidResponse: return "该仓库没有可访问的最新 Release，或 GitHub API 已达到限额。"
        }
    }
}

enum GitHubReleaseClient {
    static func latest(source: QuickSource) async throws -> GitHubRelease {
        guard let url = QuickSourceAddress.githubAPIURL(for: source) else {
            throw QuickSourceRequestError.invalidResponse
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let response = response as? HTTPURLResponse,
              response.statusCode == 200, data.count <= 2_000_000 else {
            throw QuickSourceRequestError.invalidResponse
        }
        return try JSONDecoder().decode(GitHubRelease.self, from: data)
    }
}
