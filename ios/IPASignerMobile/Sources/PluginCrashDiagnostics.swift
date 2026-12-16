import Foundation

/// Strictly local, pattern-based triage. Evidence is not a proven root cause.
struct PluginCrashFinding: Equatable {
    let code: String
    let guidance: String
}

enum PluginCrashError: Error {
    case tooLarge, invalidText
}

enum PluginCrashDiagnostics {
    static let maximumBytes = 512 * 1024

    static func examine(_ raw: Data) throws -> [PluginCrashFinding] {
        guard raw.count > 0, raw.count <= maximumBytes else { throw PluginCrashError.tooLarge }
        guard !raw.contains(0), let value = String(data: raw, encoding: .utf8) else {
            throw PluginCrashError.invalidText
        }
        let log = value.lowercased()
        var issues: [PluginCrashFinding] = []
        if log.contains("library not loaded:") || log.contains("dyld: missing symbol") ||
            (log.contains("namespace dyld") && log.contains("library missing")) {
            issues.append(PluginCrashFinding(code: "DYLD_DEPENDENCY_EVIDENCE",
                guidance: "日志含动态库加载失败线索；核对 @rpath、依赖闭包、插件架构和重签结果。"))
        }
        if (log.contains("amfi:") && log.contains("deny-mmap")) ||
            log.contains("code signature invalid") || log.contains("mapped file has team identifier") ||
            log.contains("invalid code signature") {
            issues.append(PluginCrashFinding(code: "CODESIGN_LIBRARY_EVIDENCE",
                guidance: "发现代码签名/库验证失败线索；检查每个 dylib 与主程序的 Team ID 和完整签名。"))
        }
        if log.contains("jetsamevent") || log.contains("jetsam reason") ||
            log.contains("resource_type_memory") || log.contains("memorystatus killing") {
            issues.append(PluginCrashFinding(code: "MEMORY_PRESSURE_EVIDENCE",
                guidance: "有内存压力或 Jetsam 线索；采集设备内存报告，并对比不注入新插件的版本。"))
        }
        if log.contains("app group container") &&
            (log.contains("denied") || log.contains("not available") || log.contains("failed")) {
            issues.append(PluginCrashFinding(code: "APP_GROUP_ACCESS_EVIDENCE",
                guidance: "有 App Group 容器访问失败线索；核对原应用与所有扩展的实际 entitlements。"))
        }
        if log.contains("exception type: exc_bad_access") || log.contains("exctype: exc_bad_access") {
            issues.append(PluginCrashFinding(code: "MEMORY_ACCESS_CRASH_EVIDENCE",
                guidance: "EXC_BAD_ACCESS 表示非法内存访问，不能单凭它断定是权限缺失。"))
        }
        if issues.isEmpty {
            issues.append(PluginCrashFinding(code: "NO_CLASSIFIABLE_EVIDENCE",
                guidance: "未找到支持上述故障分类的明确日志片段；需要完整设备崩溃报告和原版对照。"))
        }
        return issues
    }
}
