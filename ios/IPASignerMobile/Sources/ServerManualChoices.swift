import Foundation

/// Per-job choices, using existing Web form fields, not new entitlement grants.
struct ServerManualChoices {
    var displayName = ""
    var bundleID = ""
    var minimumIOS = ""
    var fileAccess = "inherit"
    var itunesSharing = "inherit"
    var proMotion = "inherit"
    var ipadFullscreen = "inherit"
    var groupSigning = false
    var vpnRebundle = false
    var vpnMinimal = false
    var groupIdentifier = ""
    var pluginIDs: [String] = []
    var removeURLSchemes = false
    var forceLocalizedName = false
    var sha256Only = false
    var removeExtensions = false
    var removeWatch = false
    var removeUISD = false
    var deleteOriginalAfterSign = false
    var injectExtensions = false
    var removeDylibs = ""
    var selectedDylibs: [String] = []
    var deviceUDID = ""
    private var dylibNames: [String] { removeDylibs.components(separatedBy: CharacterSet(charactersIn: ",;\r\n")).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty } }

    func fields(hasExtensions: Bool) throws -> [URLQueryItem] {
        let modes = [fileAccess, itunesSharing, proMotion, ipadFullscreen]
        let allDylibs = Set(dylibNames + selectedDylibs)
        let udid = deviceUDID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard udid.isEmpty || udid.range(of: "^[A-Za-z0-9-]{10,80}$", options: .regularExpression) != nil,
              modes.allSatisfy({ ["inherit", "on", "off"].contains($0) }),
              !(fileAccess == "on" && itunesSharing == "off"),
              displayName.count <= 80, !displayName.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              bundleID.isEmpty || (bundleID.count <= 200 && bundleID.range(of: "^[A-Za-z0-9_-]+(?:[.][A-Za-z0-9_-]+)+$", options: .regularExpression) != nil),
              minimumIOS.isEmpty || minimumIOS.range(of: "^[0-9]{1,2}(?:[.][0-9]{1,2}){0,2}$", options: .regularExpression) != nil,
              !forceLocalizedName || !displayName.isEmpty,
              pluginIDs.count <= 20, Set(pluginIDs).count == pluginIDs.count,
              !(removeExtensions && injectExtensions && !pluginIDs.isEmpty),
              removeDylibs.utf8.count <= 5000, allDylibs.count <= 50, allDylibs.allSatisfy({ !$0.hasPrefix("-") && $0.count <= 512 && !$0.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) }),
              pluginIDs.allSatisfy({ $0.range(of: "^[A-Za-z0-9_-]{1,128}$", options: .regularExpression) != nil }) else { throw Invalid.options }
        guard !(groupSigning && vpnRebundle), !vpnMinimal || (vpnRebundle && bundleID == "com.deerma.surge"), !vpnRebundle || hasExtensions else { throw Invalid.group }
        if groupSigning || vpnRebundle {
            guard !bundleID.isEmpty,
                  !groupSigning || (groupIdentifier.range(of: "^group[.][A-Za-z0-9.-]{1,180}$", options: .regularExpression) != nil &&
                  !groupIdentifier.contains("..") && !groupIdentifier.hasSuffix(".")),
                  displayName.isEmpty, minimumIOS.isEmpty, modes.allSatisfy({ $0 == "inherit" }),
                  pluginIDs.isEmpty, !removeURLSchemes, !forceLocalizedName, !sha256Only, !removeExtensions, !removeWatch, !removeUISD, !deleteOriginalAfterSign, !injectExtensions, allDylibs.isEmpty else { throw Invalid.group }
        } else if hasExtensions && !bundleID.isEmpty { throw Invalid.group }
        let fields: [String: String] = ["display_name":displayName,"bundle_id":bundleID,"min_ios":minimumIOS,
            "file_access":fileAccess,"itunes_sharing":itunesSharing,"pro_motion":proMotion,"ipad_fullscreen":ipadFullscreen,
            "group_sign": groupSigning ? "yes":"no", "group_identifier":groupSigning ? groupIdentifier:"",
            "vpn_rebundle":vpnRebundle ? "yes":"no","vpn_minimal":vpnMinimal ? "yes":"no","remove_url_schemes":removeURLSchemes ? "yes":"no",
            "force_localized_name":forceLocalizedName ? "yes":"no","sha256_only":sha256Only ? "yes":"no",
            "delete_original_after_sign":deleteOriginalAfterSign ? "yes":"no","remove_extensions":removeExtensions ? "yes":"no","remove_watch":removeWatch ? "yes":"no","remove_uisd":removeUISD ? "yes":"no","inject_extensions":injectExtensions ? "yes":"no",
            "ne_device_udid":udid,"plugin_selection_present":"1","remove_dylib_selection_present":"1","remove_dylibs_custom":dylibNames.joined(separator: "\n")]
        return fields.sorted(by: { $0.key < $1.key }).map { .init(name:$0.key,value:$0.value) } + pluginIDs.map { .init(name:"plugin_ids",value:$0) } + Array(Set(selectedDylibs)).sorted().map { .init(name:"remove_dylib_names",value:$0) }
    }
    enum Invalid: LocalizedError {
        case options, group
        var errorDescription: String? {
            switch self {
            case .options: return "高级参数不合法或相互冲突。"
            case .group: return "App Groups / VPN 模式须使用精确主 ID 和实际授权，并保留其他高级参数；两种模式不能同时启用。"
            }
        }
    }
}
