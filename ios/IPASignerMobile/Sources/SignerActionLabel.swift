import SwiftUI

/// Original template-rendered SVG assets. Inherit tint/role and Dynamic Type.
struct SignerActionLabel: View {
    let title: String
    let icon: String
    @ScaledMetric(relativeTo: .body) private var size: CGFloat = 18
    init(title: String, icon: String) { self.title = title; self.icon = icon }
    var body: some View {
        HStack(spacing: 8) {
            Image(icon).renderingMode(.template).resizable().scaledToFit().frame(width: size, height: size).accessibilityHidden(true)
            Text(title)
        }.accessibilityElement(children: .combine)
    }
}

/// Shared SVG action glyph and semantic mappings, never used to replace native
/// system alerts or change the existing action's role/disabled state.
struct SignerGlyph: View {
    let icon: String
    @ScaledMetric(relativeTo: .body) private var size: CGFloat = 18
    init(icon: String) { self.icon = icon }
    var body: some View {
        Image(icon).renderingMode(.template).resizable().scaledToFit().frame(width: size, height: size)
    }
}

enum SignerActionIcon {
    static func forSymbol(_ value: String) -> String {
        if value.contains("trash") { return "ActionDelete" }
        if value.contains("minus") || value.contains("xmark") || value.contains("slash") { return "ActionClose" }
        if value.contains("arrow.down") { return "ActionDownload" }
        if value.contains("arrow.up") { return "ActionUpload" }
        if value.contains("iphone") || value.contains("ipad") { return "ActionDevice" }
        if value.contains("bell") { return "ActionBell" }
        if value.contains("pencil") { return "ActionEdit" }
        if value.contains("calendar") || value.contains("clock") { return "ActionHistory" }
        if value.contains("person") { return "ActionAccount" }
        if value.contains("key") || value.contains("lock") || value.contains("creditcard") { return "ActionKey" }
        if value.contains("plus") { return "ActionAdd" }
        if value.contains("clockwise") || value.contains("triangle.2.circlepath") { return "ActionRefresh" }
        if value.contains("checkmark") { return "ActionCheck" }
        if value.contains("ellipsis") { return "ActionMore" }
        if value.contains("folder") { return "ActionFolder" }
        return "ActionSettings"
    }
    static func forTitle(_ title: String, role: ButtonRole?) -> String {
        func has(_ terms: [String]) -> Bool { terms.contains { title.contains($0) } }
        if has(["删除","移除","清理","清除","清空"]) { return "ActionDelete" }
        if role == .cancel || has(["取消","关闭","停止","断开"]) { return "ActionClose" }
        if has(["退出"]) { return "ActionLogout" }
        if has(["登录","账户切换","切换并验证"]) { return "ActionLogin" }
        if has(["复制"]) { return "ActionCopy" }
        if has(["上传","导入","添加"]) { return "ActionUpload" }
        if has(["下载","导出"]) { return "ActionDownload" }
        if has(["安装"]) { return "ActionInstall" }
        if has(["签名","重签"]) { return "ActionSign" }
        if has(["保存","提交","确认","应用配置"]) { return "ActionSave" }
        if has(["重命名","编辑","修改"]) { return "ActionEdit" }
        if has(["通知","提醒"]) { return "ActionBell" }
        if has(["扫描","查询","搜索"]) { return "ActionSearch" }
        if has(["刷新","检查","核对","读取","恢复","重试"]) { return "ActionRefresh" }
        if has(["设备","配对","UDID"]) { return "ActionDevice" }
        if has(["计划","续期","历史"]) { return "ActionHistory" }
        if has(["凭据","证书","密码","验证码"]) { return "ActionKey" }
        if has(["归档"]) { return "ActionArchive" }
        if has(["显示","隐藏"]) { return "ActionEye" }
        if has(["完成","选择","全选"]) { return "ActionCheck" }
        if has(["启动","生成"]) { return "ActionPlay" }
        if has(["连接","打开"]) { return "ActionLink" }
        return role == .destructive ? "ActionDelete" : "ActionSettings"
    }
}

extension SignerActionLabel {
    init(title: String, systemImage: String) { self.init(title: title, icon: SignerActionIcon.forSymbol(systemImage)) }
}

extension Button where Label == SignerActionLabel {
    init(signerTitle: String, role: ButtonRole? = nil, action: @escaping () -> Void) {
        self.init(role: role, action: action) {
            SignerActionLabel(title: signerTitle, icon: SignerActionIcon.forTitle(signerTitle, role: role))
        }
    }
}
