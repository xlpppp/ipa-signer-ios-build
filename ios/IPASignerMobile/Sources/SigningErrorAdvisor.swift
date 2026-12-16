import Foundation

/// Non-authoritative explanation of the existing server's sanitized error code.
/// Full diagnostics and Apple-issued capabilities are checked only on server.
struct SigningErrorAdvice {
    let title: String
    let nextAction: String
    let requiresNewProfile: Bool
}

enum SigningErrorAdvisor {
    static func advice(for raw: String?) -> SigningErrorAdvice {
        let code = (raw ?? "").uppercased()
        switch code {
        case "NE_EXPLICIT_PROFILE_REQUIRED", "NE_EXTENSION_PROFILE_UNAVAILABLE", "NE_EXTENSION_PROFILE_UNAUTHORIZED":
            return SigningErrorAdvice(title: "缺少精确组件描述文件",
               nextAction: "请同事在当前 Apple Team 注册目标主 App／扩展的 Explicit App ID，生成匹配的 In-House Profile；不要修改通配符 Profile 或伪造授权。", requiresNewProfile: true)
        case "NE_APP_GROUP_REQUIRED", "GROUP_PROFILE_MISSING_GROUP", "SOURCE_APP_GROUP_UNAUTHORIZED":
            return SigningErrorAdvice(title: "App Groups 授权不匹配",
               nextAction: "核对原 IPA 的实际 Group、目标 Group 与每个 App ID 的关联；重新生成 Apple 签发的 Profile 后再检查二进制映射。", requiresNewProfile: true)
        case "NE_KEYCHAIN_GROUP_REQUIRED", "GROUP_KEYCHAIN_MISSING", "GROUP_KEYCHAIN_WILDCARD":
            return SigningErrorAdvice(title: "Keychain Group 授权不匹配",
               nextAction: "核对 Team ID 与全部组件的钥匙串访问组；不能将其他 Team 的 Keychain 权限直接复制。", requiresNewProfile: true)
        case "NE_ENTITLEMENT_DENIED", "NE_REQUIRED_ENTITLEMENT_MISSING", "MINIMAL_PACKET_AUTH_REQUIRED":
            return SigningErrorAdvice(title: "功能权限未获 Apple 授权",
               nextAction: "检查是否需要 Network Extension 等受限 Capability；先获得 Apple 正式授权再创建对应 Profile。", requiresNewProfile: true)
        case "NE_PROFILE_EXPIRED", "GROUP_PROFILE_EXPIRED", "PROFILE_EXPIRED":
            return SigningErrorAdvice(title: "描述文件已过期",
               nextAction: "让管理员用当前有效证书重新生成 Profile；不要延长或编辑已签发 Profile 内的日期。", requiresNewProfile: true)
        case "MACHO_GROUP_LITERAL_NOT_FOUND", "MACHO_GROUP_TRUNCATION", "MINIMAL_LITERAL_LENGTH":
            return SigningErrorAdvice(title: "二进制 Group 映射不兼容",
               nextAction: "用只读扫描确认此 IPA 版本的旧 Group 字面量、字节长度与 Mach-O 范围；不能强制截断或跳过 LINKEDIT 检查。", requiresNewProfile: false)
        case "NE_EXTENSION_PROFILE_AMBIGUOUS", "EXT_PROFILE_NOT_UNIQUE":
            return SigningErrorAdvice(title: "存在多个可能的扩展 Profile",
               nextAction: "在原生应用详情的高级参数与扩展配置中逐组件绑定唯一的 Apple Profile，再重新预检。", requiresNewProfile: false)
        default:
            return SigningErrorAdvice(title: "签名失败，需服务器诊断",
               nextAction: "当前客户端只收到脱敏错误码。请在私有 Web 管理台查看任务详情；不要根据错误码猜测证书或权限状态。", requiresNewProfile: false)
        }
    }
}
