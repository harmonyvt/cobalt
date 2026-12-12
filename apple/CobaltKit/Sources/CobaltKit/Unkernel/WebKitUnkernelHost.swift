#if canImport(WebKit)
import Foundation
import WebKit
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Single off-screen `WKWebView` lifecycle owner (ARCHITECTURE.md Rules 1 & 12).
///
/// Kept in its own file with zero disk/JSON work so `MainThreadLintTests` verifies that the main thread
/// only creates, attaches, loads, and tears down the single WebKit view while all loopback, 9P, and JSON-RPC
/// work stays off main inside `WebKitUnkernelRuntime`.
///
/// Attaches the 1x1 invisible (`alpha = 0.01`, non-interactive) `WKWebView` to the active foreground window
/// while warm so WebKit keeps its foreground WebContent process assertion active instead of suspending
/// timers, WASM workers, and `WS /ctrl` after a few seconds.
@available(iOS 27, macOS 27, *)
@MainActor
final class WebKitUnkernelHost: NSObject, WKNavigationDelegate {
    private var webView: WKWebView?
    private var activityToken: NSObjectProtocol?
    private var keepAliveTask: Task<Void, Never>?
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

    /// Loads `url` into the single 1x1 invisible `WKWebView`, tearing down any prior instance first
    /// so at most ONE WebContent process ever exists (Rule 12).
    func load(url: URL) {
        destroy()

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = true

        let wv = WKWebView(frame: CGRect(x: 0, y: 0, width: 1, height: 1), configuration: config)
        wv.navigationDelegate = self
        #if os(iOS)
        wv.alpha = 0.01
        wv.isUserInteractionEnabled = false
        wv.isAccessibilityElement = false
        wv.accessibilityElementsHidden = true
        wv.isOpaque = false
        wv.backgroundColor = .clear
        wv.scrollView.isScrollEnabled = false
        #elseif os(macOS)
        wv.alphaValue = 0.01
        wv.setAccessibilityElement(false)
        wv.setValue(false, forKey: "drawsBackground")
        #endif
        #if DEBUG
        wv.isInspectable = true
        #endif

        self.webView = wv
        beginForegroundAssertions()
        attachToForegroundWindowIfPossible(wv)
        startKeepAlive()
        wv.load(URLRequest(url: url))
    }

    /// Ensures the active `WKWebView` is attached to the current foreground window (e.g. if booted
    /// before the initial window finished appearing or after a window swap).
    func ensureAttached() {
        guard let wv = webView else { return }
        attachToForegroundWindowIfPossible(wv)
    }

    /// Immediately releases the `WKWebView`, detaches it from any window, ends assertions, and lets
    /// WebKit tear down the WebContent process to reclaim 100% of guest WebAssembly RAM.
    func destroy() {
        keepAliveTask?.cancel()
        keepAliveTask = nil
        endForegroundAssertions()

        guard let existing = webView else { return }
        existing.stopLoading()
        existing.navigationDelegate = nil
        existing.loadHTMLString("", baseURL: nil)
        existing.removeFromSuperview()
        webView = nil
    }

    // MARK: - Window Attachment & Anti-Throttling

    private func attachToForegroundWindowIfPossible(_ wv: WKWebView) {
        #if os(iOS)
        if wv.superview != nil && wv.window != nil { return }
        guard let window = activeForegroundWindow() else { return }
        if wv.superview !== window {
            wv.removeFromSuperview()
            wv.frame = CGRect(x: 0, y: 0, width: 1, height: 1)
            window.insertSubview(wv, at: 0)
        }
        #elseif os(macOS)
        if wv.superview != nil && wv.window != nil { return }
        guard let contentView = activeForegroundContentView() else { return }
        if wv.superview !== contentView {
            wv.removeFromSuperview()
            wv.frame = NSRect(x: 0, y: 0, width: 1, height: 1)
            contentView.addSubview(wv, positioned: .below, relativeTo: contentView.subviews.first)
        }
        #endif
    }

    #if os(iOS)
    private func activeForegroundWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let foregroundScenes = scenes.filter {
            $0.activationState == .foregroundActive || $0.activationState == .foregroundInactive
        }
        for scene in foregroundScenes {
            if let key = scene.windows.first(where: { $0.isKeyWindow && !$0.isHidden }) {
                return key
            }
            if let visible = scene.windows.first(where: { !$0.isHidden }) {
                return visible
            }
        }
        for scene in scenes {
            if let key = scene.windows.first(where: { $0.isKeyWindow }) {
                return key
            }
            if let any = scene.windows.first {
                return any
            }
        }
        return nil
    }
    #elseif os(macOS)
    private func activeForegroundContentView() -> NSView? {
        let app = NSApplication.shared
        if let content = app.keyWindow?.contentView {
            return content
        }
        if let content = app.mainWindow?.contentView {
            return content
        }
        if let visible = app.windows.first(where: { $0.isVisible && $0.contentView != nil })?.contentView {
            return visible
        }
        return app.windows.first(where: { $0.contentView != nil })?.contentView
    }
    #endif

    private func beginForegroundAssertions() {
        guard activityToken == nil else { return }
        activityToken = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep],
            reason: "Unkernel Linux VM active"
        )
    }

    private func endForegroundAssertions() {
        if let token = activityToken {
            ProcessInfo.processInfo.endActivity(token)
            activityToken = nil
        }
    }

    /// Lightweight 10-second heartbeat while the VM WebView is warm in the foreground so WebKit
    /// never suspends an occluded/headless WebContent process mid-turn (stopped immediately on `destroy()`).
    private func startKeepAlive() {
        keepAliveTask?.cancel()
        keepAliveTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                guard !Task.isCancelled, let self, let wv = self.webView else { break }
                if AppLifecycle.shared.snapshot.phase == .background {
                    continue
                }
                self.attachToForegroundWindowIfPossible(wv)
                _ = try? await wv.evaluateJavaScript("0")
            }
        }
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
        keepAliveTask?.cancel()
        keepAliveTask = nil
        endForegroundAssertions()
        self.webView?.removeFromSuperview()
        self.webView = nil
        onWebContentTerminated("WKWebView WebContent process terminated (Jetsam / OOM)")
    }
}
#endif
