import Foundation

/// Static diagnostics only. dyld @rpath, weak loads and on-device runtime
/// resolution are NOT proven by finding a matching ZIP entry.
enum LinkageState: String {
    case bundled = "包内存在"
    case missing = "包内缺失"
    case system = "系统路径（未核验）"
    case needsRuntime = "需运行时验证"
    case unsafe = "路径不安全"
}

struct LinkageFinding: Identifiable {
    let slice: Int
    let command: String
    let dependency: String
    let state: LinkageState
    let candidate: String?
    var id: String { "\(slice):\(command):\(dependency)" }
}

enum IPALinkageAudit {
    private static func appRoot(_ binary: String) -> String? {
        let parts = binary.split(separator: "/").map(String.init)
        guard parts.count >= 3, parts[0] == "Payload", parts[1].hasSuffix(".app"),
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }
        return parts[0] + "/" + parts[1]
    }

    /// Resolve only within the owning app sandbox subtree.
    private static func resolve(_ suffix: String, from base: String, root: String) -> String? {
        var path = base.split(separator: "/").map(String.init)
        let rootParts = root.split(separator: "/").map(String.init)
        guard Array(path.prefix(rootParts.count)) == rootParts else { return nil }
        for component in suffix.split(separator: "/", omittingEmptySubsequences: false) {
            if component == "." { continue }
            if component == ".." {
                guard path.count > rootParts.count else { return nil }
                path.removeLast()
                continue
            }
            guard !component.isEmpty, !component.contains("\\"),
                  !component.unicodeScalars.contains(where: { $0.value < 32 }) else { return nil }
            path.append(String(component))
        }
        return path.joined(separator: "/")
    }

    static func examine(binaryPath: String, availableFiles: Set<String>,
                        dependencies: [MachODependency]) -> [LinkageFinding] {
        guard let root = appRoot(binaryPath) else { return [] }
        let directory = binaryPath.split(separator: "/").dropLast().joined(separator: "/")
        let hasExtension = binaryPath.contains(".appex/")
        return dependencies.filter { $0.command != "RPATH" && $0.command != "ID" }.map { item in
            let path = item.path
            let state: LinkageState
            var target: String?
            if path.hasPrefix("/usr/lib/") || path.hasPrefix("/System/Library/") {
                state = .system
            } else if path.hasPrefix("@loader_path/") {
                target = resolve(String(path.dropFirst("@loader_path/".count)), from: directory, root: root)
                state = target.map { availableFiles.contains($0) ? .bundled : .missing } ?? .unsafe
            } else if path.hasPrefix("@executable_path/") {
                if hasExtension {
                    state = .needsRuntime // extension executable location requires separate metadata
                } else {
                    target = resolve(String(path.dropFirst("@executable_path/".count)), from: root, root: root)
                    state = target.map { availableFiles.contains($0) ? .bundled : .missing } ?? .unsafe
                }
            } else if path.hasPrefix("@rpath/") {
                state = .needsRuntime // LC_RPATH + dyld resolution cannot be inferred here
            } else {
                state = .unsafe // untrusted absolute or non-dyld-relative path
            }
            return LinkageFinding(slice: item.slice, command: item.command, dependency: path,
                                  state: state, candidate: target)
        }
    }
}
