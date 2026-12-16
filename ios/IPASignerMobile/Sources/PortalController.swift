import SwiftUI
import WebKit

/// Persistent, system-managed HTTP cookie storage; no WKWebView and no HTML
/// navigation. The existing class name is retained for native view wiring.
@MainActor final class PortalController: ObservableObject {
    let cookieStore = WKWebsiteDataStore.default().httpCookieStore
    @Published private(set) var server: URL?
    func disconnect() { server = nil }
    func configure(_ base: URL) { if server != base { server = base } }
}
