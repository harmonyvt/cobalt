import Foundation
import WebKit

/// Single off-screen `WKWebView` lifecycle owner (ARCHITECTURE.md Rules 1 & 12).
///
/// Kept in its own file with zero disk/JSON work so `MainThreadLintTests` verifies that the main thread
/// only creates, loads, and tears down the single WebKit view while all loopback, 9P, and JSON-RPC work
/// stays off main inside `WebKitUnkernelRuntime`.
@available(iOS 27, macOS 27, *)
@MainActor
final class WebKitUnkernelHost: NSObject, WKNavigationDelegate {
    private var webView: WKWebView?
    private let onNavigationError: @Sendable (String) -> Void
    private let onWebContentTerminated: @Sendable (String) -> Void

    init(
        onNavigationError: @escaping @Sendable (String) -> Void,
        onWebContentTerminated: @escaping @Sendable (String) -> Void
    ) {
        self.onNavigationError = onNavigationError
        self.onWebContentTerminated = onWebContentTerminated
        super.init()
    }

    var isLoaded: Bool {
        webView != nil
    }

    /// Loads `url` into the single off-screen `WKWebView`, tearing down any prior instance first
    /// so at most ONE WebContent process ever exists (Rule 12).
    func load(url: URL) {
        destroy()

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = true

        let wv = WKWebView(frame: CGRect(x: 0, y: 0, width: 16, height: 16), configuration: config)
        wv.navigationDelegate = self
        #if DEBUG
        wv.isInspectable = true
        #endif
        self.webView = wv
        wv.load(URLRequest(url: url))
    }

    /// Immediately releases the `WKWebView` so WebKit tears down the WebContent process and reclaims
    /// 100% of guest WebAssembly RAM.
    func destroy() {
        guard let existing = webView else { return }
        existing.stopLoading()
        existing.navigationDelegate = nil
        existing.loadHTMLString("", baseURL: nil)
        webView = nil
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        _ = (webView, navigation)
        onNavigationError(error.localizedDescription)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        _ = (webView, navigation)
        onNavigationError(error.localizedDescription)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        _ = webView
        self.webView = nil
        onWebContentTerminated("WKWebView WebContent process terminated (Jetsam / OOM)")
    }
}
