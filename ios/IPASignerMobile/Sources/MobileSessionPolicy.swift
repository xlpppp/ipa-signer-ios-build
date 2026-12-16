import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum MobileSessionPolicy {
    enum Outcome: Equatable { case accepted, needsLogin, rejected }
    // A user-approved installation may not cross a session, leave the foreground,
    // or resume a cancelled navigation task.
    static func permitsInstall(expected: UUID, current: UUID, authenticated: Bool,
                               foreground: Bool, cancelled: Bool) -> Bool {
        expected == current && authenticated && foreground && !cancelled
    }
    static func exactSecureCookie(_ cookie: HTTPCookie, origin: URL) -> Bool {
        cookie.isSecure && cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased() == origin.host?.lowercased()
    }
    static func applicable(_ cookie: HTTPCookie, target: URL, origin: URL, now: Date = Date()) -> Bool {
        guard ServerAddress.sameOrigin(target, as: origin), exactSecureCookie(cookie, origin: origin),
              cookie.expiresDate.map({ $0 > now }) ?? true else { return false }
        let path = target.path.isEmpty ? "/" : target.path
        let scope = cookie.path
        return scope == "/" || path == scope || (path.hasPrefix(scope) && (scope.hasSuffix("/") || path.dropFirst(scope.count).first == "/"))
    }
    static func outcome(status: Int, location: String?, target: URL, origin: URL, method: String, contentType: String) -> Outcome {
        guard ServerAddress.sameOrigin(target, as: origin) else { return .rejected }
        if status == 401 || status == 403 { return .needsLogin }
        if (300...399).contains(status) {
            guard let location, let redirect = URL(string: location, relativeTo: target)?.absoluteURL,
                  ServerAddress.sameOrigin(redirect, as: origin) else { return .rejected }
            if redirect.path == "/login" || redirect.path == "/login/" { return .needsLogin }
            return method == "POST" && (status == 302 || status == 303) && redirect.path == "/" ? .accepted : .rejected
        }
        guard (200...299).contains(status) else { return .rejected }
        if target.path.hasPrefix("/api/") {
            let artifact = target.path.range(of: "^/api/mobile/v1/sync/artifact/(original|signed|external)/[0-9a-f]{32}$", options: .regularExpression) != nil
            if artifact {
                guard (status == 200 || status == 206), contentType.lowercased().hasPrefix("application/octet-stream") else { return .rejected }
            } else if !contentType.lowercased().contains("application/json") { return .rejected }
        }
        return .accepted
    }
}
