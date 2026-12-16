import Foundation

/// Dylib-only dependency preflight. A copy of each dylib is staged under the
/// main app's Frameworks directory, not executed on device during inspection.
struct StagedDylib {
    let name: String
    let data: Data
    let weak: Bool
}

enum PluginBundleError: LocalizedError {
    case emptySelection, duplicateName, invalidLibrary, missingDependency(String)
    case externalAbsoluteDependency, cyclicDependency, totalSizeExceeded

    var errorDescription: String? {
        switch self {
        case .emptySelection: return "请选择 1~20 个 dylib 文件。"
        case .duplicateName: return "插件名称重复或与已有 Frameworks 文件冲突。"
        case .invalidLibrary: return "插件不是支持的 Mach-O dylib，或文件名/大小不合规。"
        case .missingDependency(let value): return "插件引用了未提供的非系统依赖：\(value)"
        case .externalAbsoluteDependency: return "插件存在无法在当前安装环境确认的绝对路径依赖。"
        case .cyclicDependency: return "插件之间存在循环依赖，需先调整加载关系。"
        case .totalSizeExceeded: return "插件总大小超过 256 MiB 上限。"
        }
    }
}

enum PluginBundlePlan {
    private static let maxPlugins = 20
    private static let maxSize = 256 * 1024 * 1024
    private static let allowedSystemRoots = ["/System/Library/", "/usr/lib/"]
    private static let loaderPrefixes = ["@rpath/", "@loader_path/", "@executable_path/Frameworks/"]

    static func order(_ plugins: [StagedDylib], existingNames: Set<String> = []) throws -> [StagedDylib] {
        guard !plugins.isEmpty, plugins.count <= maxPlugins else { throw PluginBundleError.emptySelection }
        let names = plugins.map(\.name)
        guard names.allSatisfy(MachOPluginInjector.safePluginName),
              Set(names).count == names.count else { throw PluginBundleError.invalidLibrary }
        guard existingNames.isDisjoint(with: Set(names)) else { throw PluginBundleError.duplicateName }
        let size = plugins.reduce(Int64(0)) { $0 + Int64($1.data.count) }
        guard size <= maxSize else { throw PluginBundleError.totalSizeExceeded }
        let owned = Set(names)
        var needs: [String: Set<String>] = [:]
        for plugin in plugins {
            guard !plugin.data.isEmpty, plugin.data.count <= MachODependencies.maximumBytes else {
                throw PluginBundleError.invalidLibrary
            }
            let loads = try MachODependencies.inspect(plugin.data)
            var deps: Set<String> = []
            for item in loads where item.command == "LOAD" || item.command == "WEAK" || item.command == "REEXPORT" {
                let path = item.path
                if allowedSystemRoots.contains(where: { path.hasPrefix($0) }) { continue }
                guard loaderPrefixes.contains(where: { path.hasPrefix($0) }),
                      !path.contains(".."), !path.contains("\\"), !path.contains("//") else {
                    throw PluginBundleError.externalAbsoluteDependency
                }
                let part = String(path.split(separator: "/").last ?? "")
                if part.hasPrefix("libswift") && part.hasSuffix(".dylib") { continue }
                guard MachOPluginInjector.safePluginName(part) else {
                    throw PluginBundleError.externalAbsoluteDependency
                }
                if owned.contains(part) { deps.insert(part) }
                else if !existingNames.contains(part) { throw PluginBundleError.missingDependency(part) }
            }
            needs[plugin.name] = deps
        }
        // Deterministic topological order with all plugin dependencies before clients.
        var ordered: [StagedDylib] = []
        var completed: Set<String> = []
        while ordered.count < plugins.count {
            guard let item = plugins.sorted(by: { $0.name < $1.name }).first(where: {
                !completed.contains($0.name) && (needs[$0.name] ?? []).isSubset(of: completed)
            }) else { throw PluginBundleError.cyclicDependency }
            ordered.append(item)
            completed.insert(item.name)
        }
        return ordered
    }
}
