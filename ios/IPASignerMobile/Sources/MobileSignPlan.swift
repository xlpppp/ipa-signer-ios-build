import Foundation

/// Client-side validation only; the Flask signing route remains authoritative.
/// No capability, entitlement, extension profile or signing credential is created here.
struct MobileSigningChoices {
    var displayName = ""
    var minimumIOS = ""
    var pluginIDs: [String] = []

    enum ValidationError: LocalizedError {
        case missingIdentity, invalidDisplayName, invalidIOSVersion
        case tooManyPlugins, unauthorizedPlugin, extensionsNeedReview
        var errorDescription: String? {
            switch self {
            case .missingIdentity: return "签名应用、Profile 或 CSRF 会话无效。"
            case .invalidDisplayName: return "应用名称不能超过 80 字符或包含控制字符。"
            case .invalidIOSVersion: return "最低 iOS 版本须为 12.0～30.99 之间的版本号。"
            case .tooManyPlugins: return "本次最多选择 20 个已绑定插件，且不能重复。"
            case .unauthorizedPlugin: return "插件必须已绑定到当前应用；请在管理台绑定后再提交。"
            case .extensionsNeedReview: return "存在 App Extension，必须先通过服务端 GROUP/VPN 组件签名审核。"
            }
        }
    }

    func formItems(appID: String, profileID: String, csrf: String,
                   availablePluginIDs: Set<String>, extensionCount: Int) throws -> [URLQueryItem] {
        guard Self.safeID(appID), Self.safeID(profileID), !csrf.isEmpty else {
            throw ValidationError.missingIdentity
        }
        guard extensionCount == 0 else { throw ValidationError.extensionsNeedReview }
        let name = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name.count <= 80 && !name.unicodeScalars.contains(where: {
            CharacterSet.controlCharacters.contains($0)
        }) else { throw ValidationError.invalidDisplayName }
        let version = minimumIOS.trimmingCharacters(in: .whitespacesAndNewlines)
        if !version.isEmpty {
            guard version.range(of: "^([1-9][0-9]?)[.]([0-9]{1,2})(?:[.]([0-9]{1,2}))?$",
                                options: .regularExpression) != nil,
                  let major = Int(version.split(separator: ".")[0]),
                  (12...30).contains(major) else { throw ValidationError.invalidIOSVersion }
        }
        guard pluginIDs.count <= 20 && Set(pluginIDs).count == pluginIDs.count else {
            throw ValidationError.tooManyPlugins
        }
        guard pluginIDs.allSatisfy({ Self.safeID($0) && availablePluginIDs.contains($0) }) else {
            throw ValidationError.unauthorizedPlugin
        }
        var items: [URLQueryItem] = [
            .init(name: "app_id", value: appID),
            .init(name: "profile_id", value: profileID),
            .init(name: "csrf_token", value: csrf),
            .init(name: "plugin_selection_present", value: "1"),
            .init(name: "display_name", value: name),
            .init(name: "min_ios", value: version),
            .init(name: "file_access", value: "inherit"),
            .init(name: "itunes_sharing", value: "inherit"),
            .init(name: "pro_motion", value: "inherit"),
            .init(name: "ipad_fullscreen", value: "inherit"),
            .init(name: "vpn_rebundle", value: "no"),
            .init(name: "vpn_minimal", value: "no"),
            .init(name: "group_sign", value: "no"),
        ]
        for id in pluginIDs { items.append(.init(name: "plugin_ids", value: id)) }
        return items
    }

    static func ownPresetItems(appID: String, csrf: String) throws -> [URLQueryItem] {
        guard safeID(appID), !csrf.isEmpty else { throw ValidationError.missingIdentity }
        return [
            .init(name: "app_id", value: appID),
            .init(name: "profile_id", value: "__hf12_auto__"),
            .init(name: "csrf_token", value: csrf),
            .init(name: "bundle_id", value: "com.deerma.ipasigner.mobile"),
            .init(name: "group_identifier", value: "group.com.deerma.ipasigner.mobile"),
            .init(name: "group_sign", value: "yes"),
            .init(name: "vpn_rebundle", value: "no"),
            .init(name: "vpn_minimal", value: "no"),
            .init(name: "plugin_selection_present", value: "1")
        ]
    }

    private static func safeID(_ input: String) -> Bool {
        !input.isEmpty && input.count <= 128 &&
            input.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil
    }
}
