import Foundation

/// The LAN HTTP server may mutate the vault only after the user explicitly
/// enables a foreground write session. This policy is portable/testable on Linux.
enum LocalDAVWritePolicy {
    static let maximumUploadBytes: Int64 = 512 * 1024 * 1024

    static func mayWrite(_ userOptIn: Bool, method: String) -> Bool {
        userOptIn && ["PUT", "MKCOL", "MOVE", "DELETE"].contains(method)
    }

    static func validPut(headers: [String: String], length: Int64?) -> Bool {
        guard headers["if-none-match"] == "*", let length,
              length >= 0, length <= maximumUploadBytes else { return false }
        return headers["content-range"] == nil && headers["transfer-encoding"] == nil &&
            (headers["expect"] == nil || headers["expect"]?.lowercased() == "100-continue")
    }

    static func validMove(headers: [String: String], source: String) -> String? {
        guard headers["overwrite"]?.uppercased() == "F",
              let raw = headers["destination"], raw.utf8.count <= 4096,
              let sourceURL = URLComponents(string: source),
              let dstURL = URLComponents(string: raw),
              let host = sourceURL.host?.lowercased(),
              dstURL.scheme?.lowercased() == "http", dstURL.host?.lowercased() == host,
              dstURL.port == sourceURL.port,
              dstURL.user == nil, dstURL.password == nil,
              dstURL.query == nil, dstURL.fragment == nil,
              sourceURL.query == nil, sourceURL.fragment == nil,
              !dstURL.percentEncodedPath.contains("//") else { return nil }
        return dstURL.percentEncodedPath
    }

    static func sameDirectory(_ source: LocalDAVResource, _ target: LocalDAVResource) -> Bool {
        switch (source, target) {
        case (.file(let old), .file(let new)):
            return old != new
        case (.nestedFile(let oldFolder, let old), .nestedFile(let newFolder, let new)):
            return oldFolder == newFolder && old != new
        default:
            return false
        }
    }
}
