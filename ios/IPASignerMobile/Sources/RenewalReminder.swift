import Foundation
import UserNotifications

/// One local review reminder, explicitly enabled by the operator. No account
/// alias, bundle ID, server URL or credential appears in notification content.
@MainActor
struct RenewalReminder {
    static let identifier = "ipa-signer.renewal-review"
    enum Failure: LocalizedError {
        case denied, invalidInterval
        var errorDescription: String? {
            switch self {
            case .denied: return "通知权限未授权，请在系统设置中开启。"
            case .invalidInterval: return "续签检查间隔无效，请重新获取账户状态。"
            }
        }
    }

    static func schedule(days: Int) async throws {
        guard (1...7).contains(days) else { throw Failure.invalidInterval }
        let center = UNUserNotificationCenter.current()
        guard try await center.requestAuthorization(options: [.alert, .sound]) else { throw Failure.denied }
        let content = UNMutableNotificationContent()
        content.title = "IPA Signer"
        content.body = "签名授权到期检查：请打开应用重新核对证书与描述文件。"
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: TimeInterval(days * 86400), repeats: false)
        try await center.add(UNNotificationRequest(identifier: identifier, content: content, trigger: trigger))
    }

    static func cancel() {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [identifier])
        center.removeDeliveredNotifications(withIdentifiers: [identifier])
    }

    static func pending() async -> Bool {
        await UNUserNotificationCenter.current().pendingNotificationRequests().contains { $0.identifier == identifier }
    }
}
