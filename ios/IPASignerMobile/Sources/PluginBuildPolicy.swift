import Foundation

/// An *offline build* selection. This never claims to pause a dylib after installation.
enum PluginBuildMode: String {
    case injectEnabled = "INJECT_ENABLED_AT_REPACK"
    case noNewPlugins = "COPY_SOURCE_WITHOUT_NEW_INJECTION"
}

struct PluginBuildRule: Equatable {
    let name: String
    let enabled: Bool
    let weak: Bool
}

struct PluginBuildDecision {
    let mode: PluginBuildMode
    let enabledNames: [String]
    let weakNames: Set<String>
    let unchangedSourceCopy: Bool
}

enum PluginBuildPolicyError: Error, Equatable {
    case unsafeName, duplicate, weakDisabled, tooManyEnabled, noneEnabled
}

enum PluginBuildPolicy {
    /// The import file itself may contain older plugins: no-new-injection is NOT uninstall.
    static func resolve(_ rules: [PluginBuildRule], mode: PluginBuildMode) throws -> PluginBuildDecision {
        var names = Set<String>()
        var enabled: [String] = []
        var weak = Set<String>()
        for rule in rules {
            let name = rule.name
            guard name.hasSuffix(".dylib"), name.utf8.count <= 100, name.count > 6,
                  !name.hasPrefix("."), !name.contains("/"), !name.contains("\\"),
                  !name.contains(".."),
                  name.utf8.allSatisfy({ "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-".utf8.contains($0) }) else {
                throw PluginBuildPolicyError.unsafeName
            }
            guard names.insert(name).inserted else { throw PluginBuildPolicyError.duplicate }
            if rule.weak && !rule.enabled { throw PluginBuildPolicyError.weakDisabled }
            if rule.enabled {
                enabled.append(name)
                if rule.weak { weak.insert(name) }
            }
        }
        guard enabled.count <= 20 else { throw PluginBuildPolicyError.tooManyEnabled }
        if mode == .injectEnabled && enabled.isEmpty { throw PluginBuildPolicyError.noneEnabled }
        return PluginBuildDecision(mode: mode,
                                   enabledNames: mode == .injectEnabled ? enabled.sorted() : [],
                                   weakNames: mode == .injectEnabled ? weak : [],
                                   unchangedSourceCopy: mode == .noNewPlugins)
    }
}
