import SwiftUI

@main
struct IPASignerMobileApp: App {
    @UIApplicationDelegateAdaptor(LocalRenewalAppDelegate.self) private var renewalDelegate
    @AppStorage(AppAppearance.key) private var appearance = AppAppearance.system.rawValue
    @AppStorage(AppAccent.key) private var accent = AppAccent.mint.rawValue
    var body: some Scene {
        WindowGroup {
            ContentView()
                .tint(AppAccent.resolve(accent).color)
                .accentColor(AppAccent.resolve(accent).color)
                .preferredColorScheme(AppAppearance.resolve(appearance).colorScheme)
        }
    }
}
