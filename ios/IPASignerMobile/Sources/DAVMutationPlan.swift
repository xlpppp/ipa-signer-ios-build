import Foundation

/// Deterministic, testable WebDAV mutation guard. URLs are always scoped to
/// the configured HTTPS share; no cookies or credentials are embedded in paths.
enum DAVMutationError: LocalizedError {
    case unsafeName, unsafeTarget, rootMutation
    var errorDescription: String? {
        switch self {
        case .unsafeName: return "名称不能包含路径、特殊 URL 字符或控制字符（最多 150 字节）。"
        case .unsafeTarget: return "WebDAV 目标必须留在已配置的 HTTPS 共享根目录下。"
        case .rootMutation: return "禁止重命名或删除 WebDAV 共享根目录。"
        }
    }
}

enum DAVMutationPlan {
    static func safeName(_ name: String) -> Bool {
        guard !name.isEmpty, name == name.trimmingCharacters(in: .whitespacesAndNewlines),
              name != ".", name != "..", name.utf8.count <= 150,
              !name.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else {
            return false
        }
        return !name.contains("/") && !name.contains("\\") && !name.contains(":") &&
            !name.contains("?") && !name.contains("#") && !name.contains("%")
    }

    static func child(root: URL, directory: URL, name: String, isDirectory: Bool) throws -> URL {
        guard safeName(name) else { throw DAVMutationError.unsafeName }
        guard URLScope.contains(root: root, candidate: directory) else {
            throw DAVMutationError.unsafeTarget
        }
        let result = directory.appendingPathComponent(name, isDirectory: isDirectory)
        guard URLScope.contains(root: root, candidate: result),
              result.standardized.path != directory.standardized.path else {
            throw DAVMutationError.unsafeTarget
        }
        return result
    }

    static func rename(root: URL, source: URL, name: String, directory: Bool) throws -> URL {
        guard URLScope.contains(root: root, candidate: source) else {
            throw DAVMutationError.unsafeTarget
        }
        guard source.standardized.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) !=
                root.standardized.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) else {
            throw DAVMutationError.rootMutation
        }
        let target = try child(root: root, directory: source.deletingLastPathComponent(),
                               name: name, isDirectory: directory)
        guard source.standardized.path != target.standardized.path else {
            throw DAVMutationError.unsafeName
        }
        return target
    }

    static func allowFileDelete(root: URL, source: URL, directory: Bool) throws {
        guard !directory, URLScope.contains(root: root, candidate: source) else {
            throw DAVMutationError.unsafeTarget
        }
        guard source.standardized.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) !=
              root.standardized.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) else {
            throw DAVMutationError.rootMutation
        }
    }
}
