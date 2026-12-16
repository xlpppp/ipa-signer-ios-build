import Foundation

/// Canonical server-side OpenList paths (JSON `path` field, not URL strings).
/// Prevents traversal even if a remote directory name is hostile.
enum OpenListPath {
    static func normalized(_ raw: String) -> String? {
        guard raw == "/" || (raw.hasPrefix("/") && !raw.hasPrefix("//") && !raw.hasSuffix("/")) else {
            return nil
        }
        if raw == "/" { return "/" }
        let segments = raw.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        guard !segments.isEmpty && segments.allSatisfy({ safeComponent(String($0)) }) else { return nil }
        return "/" + segments.joined(separator: "/")
    }

    static func safeComponent(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 240 && name != "." && name != ".." &&
            !name.contains("/") && !name.contains("\\") && !name.contains("%") &&
            !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    }

    static func appending(_ name: String, to parent: String) -> String? {
        guard let parent = normalized(parent), safeComponent(name) else { return nil }
        return parent == "/" ? "/" + name : parent + "/" + name
    }

    static func parent(of raw: String, boundedBy root: String) -> String? {
        guard let path = normalized(raw), let anchor = normalized(root), path != anchor,
              path.hasPrefix(anchor == "/" ? "/" : anchor + "/") else { return nil }
        let remaining = path.dropLast(path.split(separator: "/").last?.count ?? 0)
        let truncated = String(remaining).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let result = truncated.isEmpty ? "/" : "/" + truncated
        return result == anchor || result.hasPrefix(anchor == "/" ? "/" : anchor + "/") ? result : nil
    }
}
