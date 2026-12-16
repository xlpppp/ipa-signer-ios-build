import Foundation
import BackgroundTasks
import UIKit
import UserNotifications

@MainActor enum LocalRenewalBackground {
    static let identifier = "com.deerma.ipasigner.mobile.renewal"
    static func schedule(_ due: Date?) {
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
        guard let due else { return }
        let request = BGProcessingTaskRequest(identifier: identifier)
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = false
        request.earliestBeginDate = max(due, Date().addingTimeInterval(60))
        do { try BGTaskScheduler.shared.submit(request) }
        catch { LocalRenewalWorkspace.shared.message = "后台续期调度不可用；请在前台执行。" }
    }
}

@MainActor final class LocalRenewalAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = SignerNotificationPresentation.shared
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: LocalRenewalBackground.identifier, using: .main) { task in
            let work = Task { @MainActor in
                let completed = await LocalRenewalWorkspace.shared.refreshDue()
                task.setTaskCompleted(success: completed && !Task.isCancelled)
            }
            task.expirationHandler = { work.cancel() }
        }
        if !registered { LocalRenewalWorkspace.shared.message = "后台续期注册失败；可使用前台操作。" }
        LocalRenewalWorkspace.shared.scheduleBackground()
        MobilePushCoordinator.shared.registerAtLaunch()
        return true
    }
    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        MobilePushCoordinator.shared.registered(deviceToken)
    }
    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        MobilePushCoordinator.shared.registrationFailed()
    }
}
