import CobaltKit
import SwiftUI
import WebKit
#if os(iOS)
import UIKit
#endif

/// `@MainActor` bridge driving the UI-only xterm.js `WKWebView` (`terminal.html` / `window.cobaltTerm`).
///
/// Closing `TerminalScreen` releases only this display WebView; the compute `WKWebView` and live PTY
/// sessions inside `UnkernelEngine` stay alive and replay 64 KiB scrollback on re-attach.
@MainActor
@Observable
final class TerminalWebController {
    @ObservationIgnored weak var webView: WKWebView?
    @ObservationIgnored var onCtrlArmedChanged: (@MainActor (Bool) -> Void)?
    var loadedSessionId: String?
    var isReady = false

    func sendText(_ text: String) {
        guard !text.isEmpty else { return }
        let literal = Self.jsStringLiteral(text)
        evaluate("window.cobaltTerm?.sendText(\(literal))")
    }

    func sendControl(_ signal: String) {
        guard !signal.isEmpty else { return }
        let literal = Self.jsStringLiteral(signal)
        evaluate("window.cobaltTerm?.sendControl(\(literal))")
    }

    func setCtrlArmed(_ armed: Bool) {
        evaluate("window.cobaltTerm?.setCtrlArmed(\(armed ? "true" : "false"))")
    }

    func setFontSize(_ size: Int) {
        let clamped = max(10, min(18, size))
        evaluate("window.cobaltTerm?.setFontSize(\(clamped))")
    }

    func clear() {
        evaluate("window.cobaltTerm?.clear()")
    }

    func switchSession(_ sessionId: String) {
        guard !sessionId.isEmpty else { return }
        loadedSessionId = sessionId
        let literal = Self.jsStringLiteral(sessionId)
        evaluate("window.cobaltTerm?.switchSession(\(literal))")
    }

    func focus() {
        evaluate("window.cobaltTerm?.focus()")
    }

    func blur() {
        evaluate("window.cobaltTerm?.blur()")
        #if os(iOS)
        webView?.endEditing(true)
        webView?.resignFirstResponder()
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        #endif
    }

    func fit() {
        evaluate("window.cobaltTerm?.fit()")
    }

    func getSelection() async -> String {
        guard let webView else { return "" }
        do {
            let value = try await webView.evaluateJavaScript("window.cobaltTerm?.getSelection() ?? ''")
            return value as? String ?? ""
        } catch {
            return ""
        }
    }

    private func evaluate(_ script: String) {
        guard let webView else { return }
        webView.evaluateJavaScript(script, completionHandler: nil)
    }

    /// Pure-Swift JavaScript double-quoted string literal escaping (zero JSONEncoder on `@MainActor`).
    private static func jsStringLiteral(_ value: String) -> String {
        var out = "\""
        out.reserveCapacity(value.count + 4)
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 0x22: out += "\\\""
            case 0x5C: out += "\\\\"
            case 0x0A: out += "\\n"
            case 0x0D: out += "\\r"
            case 0x09: out += "\\t"
            case 0x08: out += "\\b"
            case 0x0C: out += "\\f"
            case 0x2028: out += "\\u2028"
            case 0x2029: out += "\\u2029"
            case 0x00..<0x20:
                let hex = String(scalar.value, radix: 16, uppercase: false)
                out += "\\u" + String(repeating: "0", count: max(0, 4 - hex.count)) + hex
            default:
                out.unicodeScalars.append(scalar)
            }
        }
        out += "\""
        return out
    }
}

/// Interactive terminal pane hosting the session tab bar, live xterm.js WebView
/// (or native preview console when backed by `PreviewUnkernelRuntime`), amber rootfs setup gate,
/// and boot empty state.
struct TerminalXtermPane: View {
    let model: AppModel
    @Binding var selectedSessionId: String?
    @Binding var fontSize: Int
    @Binding var ctrlSticky: Bool
    let controller: TerminalWebController

    @State private var webURL: URL?
    @State private var booting = false
    @State private var errorMessage: String?

    private var store: UnkernelStore { model.unkernel }
    private var snap: UnkernelSnapshot { store.snapshot }
    private var activePTYs: [UnkernelPTYInfo] { snap.activePTYs }
    private var openPTYCount: Int { activePTYs.filter { !$0.exited }.count }

    private var needsRootfsSetup: Bool {
        snap.isSupported && (snap.state == .imageMissing || store.installedImageList.isEmpty)
    }

    var body: some View {
        VStack(spacing: 0) {
            sessionTabBar

            Divider().overlay(CobaltColor.hairline)

            if let errorMessage, selectedSessionId != nil, activePTYs.contains(where: { $0.id == selectedSessionId }) {
                HStack(spacing: 8) {
                    Image(systemName: Symbol.error)
                        .foregroundStyle(CobaltColor.errorText)
                        .accessibilityHidden(true)
                    Text(errorMessage)
                        .font(CobaltType.captionSmall)
                        .foregroundStyle(CobaltColor.errorText)
                        .lineLimit(2)
                    Spacer(minLength: 4)
                    Button {
                        self.errorMessage = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(CobaltColor.caption)
                            .frame(minWidth: 28, minHeight: 28)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("dismiss error")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(CobaltColor.errorText.opacity(0.12))
            }

            ZStack {
                Color.black

                if let sid = selectedSessionId, activePTYs.contains(where: { $0.id == sid }) {
                    if let webURL {
                        TerminalWebViewRepresentable(
                            url: webURL,
                            sessionId: sid,
                            fontSize: fontSize,
                            ctrlArmed: ctrlSticky,
                            controller: controller
                        )
                        .ignoresSafeArea(.container, edges: [])
                    } else {
                        PreviewTerminalConsole(
                            store: store,
                            sessionId: sid,
                            fontSize: fontSize
                        )
                    }
                } else if needsRootfsSetup {
                    ScrollView {
                        VStack(spacing: 16) {
                            TerminalRootfsSetupCard(model: model)
                        }
                        .padding(20)
                        .frame(maxWidth: .infinity)
                    }
                } else {
                    emptyBootView
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Color.black)
        .task(id: "\(selectedSessionId ?? ""):\(snap.loopbackPort ?? 0)") {
            await syncWebURL()
        }
        .onChange(of: activePTYs) { _, ptys in
            reconcileSelection(with: ptys)
        }
        .onChange(of: fontSize) { _, next in
            controller.setFontSize(next)
        }
        .onChange(of: ctrlSticky) { _, armed in
            controller.setCtrlArmed(armed)
        }
        .onAppear {
            controller.onCtrlArmedChanged = { armed in
                if ctrlSticky != armed {
                    ctrlSticky = armed
                }
            }
        }
        .task {
            await store.refreshInstalledImages()
            reconcileSelection(with: activePTYs)
            await syncWebURL()
        }
    }

    // MARK: - Session Tab Bar

    private var sessionTabBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(Array(activePTYs.enumerated()), id: \.element.id) { idx, pty in
                    TerminalSessionTabChip(
                        index: idx + 1,
                        name: pty.name,
                        isMCP: pty.origin.isMCP,
                        exited: pty.exited,
                        selected: pty.id == selectedSessionId,
                        onSelect: {
                            selectedSessionId = pty.id
                            if webURL != nil {
                                controller.switchSession(pty.id)
                            }
                        },
                        onClose: {
                            Task { await closePTY(id: pty.id) }
                        }
                    )
                }

                if openPTYCount < UnkernelEngine.maxConcurrentPTYs {
                    Button {
                        Task { await openNewShell() }
                    } label: {
                        Label("new shell", systemImage: "plus")
                            .labelStyle(.iconOnly)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(CobaltColor.text)
                            .frame(minWidth: 34, minHeight: 34)
                            .mediaGlassCircle(interactive: true)
                            .frame(minWidth: Metrics.hit, minHeight: Metrics.hit)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(booting || !snap.isSupported || needsRootfsSetup)
                    .accessibilityLabel("new shell")
                    .accessibilityIdentifier("terminal.tab.add")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 2)
        }
        .frame(minHeight: Metrics.hit)
        .background(Color.black)
    }

    // MARK: - Cold / Empty Boot View

    private var emptyBootView: some View {
        VStack(spacing: 14) {
            Image(systemName: "terminal")
                .font(.system(size: 32, weight: .regular))
                .foregroundStyle(CobaltColor.caption)
                .accessibilityHidden(true)

            Text(snap.isSupported ? "on-device linux" : "requires ios 27 or macos 27")
                .font(CobaltType.sheetTitle)
                .foregroundStyle(CobaltColor.text)

            Text(emptySubtitle)
                .font(CobaltType.caption)
                .foregroundStyle(CobaltColor.caption)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 300)

            if let errorMessage {
                Text(errorMessage)
                    .font(CobaltType.captionSmall)
                    .foregroundStyle(CobaltColor.errorText)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 320)
            }

            if snap.isSupported {
                Button {
                    Task { await openNewShell() }
                } label: {
                    if booting || snap.state == .booting {
                        Label("booting…", systemImage: "bolt.horizontal.circle")
                    } else {
                        Label("boot shell", systemImage: "play.fill")
                    }
                }
                .buttonStyle(.cobaltPrimary(fullWidth: false))
                .disabled(booting || snap.state == .booting)
                .accessibilityIdentifier("terminal.bootShell")
            }
        }
        .padding(24)
    }

    private var emptySubtitle: String {
        if !snap.isSupported {
            return "unkernel needs webkit jspi support to run alpine linux on-device."
        }
        if snap.state.isReady {
            return "vm is warm (\(snap.ramMB) mb). open a shell session in /mnt/io."
        }
        if snap.state == .booting || booting {
            return "starting alpine rootfs and attaching 9p workspace…"
        }
        return "alpine linux with bash, fx, python, ffmpeg, and yt-dlp mounted at /mnt/io."
    }

    // MARK: - Actions

    private func openNewShell() async {
        guard !booting else { return }
        booting = true
        errorMessage = nil
        defer { booting = false }
        do {
            if !store.snapshot.state.isReady {
                _ = try await store.boot(
                    profile: model.settings.unkernelProfile,
                    allowLanEgress: model.settings.unkernelAllowLanEgress
                )
            }
            let nextNumber = store.snapshot.activePTYs.count + 1
            let pty = try await store.openPTY(
                name: "#\(nextNumber) bash",
                shell: "/bin/sh",
                cwd: "/mnt/io",
                cols: 80,
                rows: 24,
                origin: .user
            )
            selectedSessionId = pty.id
            await syncWebURL()
        } catch {
            errorMessage = error.localizedDescription.lowercased()
        }
    }

    private func closePTY(id: String) async {
        do {
            try await store.closePTY(sessionId: id)
            reconcileSelection(with: store.snapshot.activePTYs)
            await syncWebURL()
        } catch {
            errorMessage = error.localizedDescription.lowercased()
        }
    }

    private func reconcileSelection(with ptys: [UnkernelPTYInfo]) {
        if let current = selectedSessionId, ptys.contains(where: { $0.id == current }) {
            return
        }
        selectedSessionId = ptys.first(where: { !$0.exited })?.id ?? ptys.first?.id
    }

    private func syncWebURL() async {
        guard let sid = selectedSessionId else {
            webURL = nil
            return
        }
        let resolved = await store.terminalWebURL(sessionId: sid, fontSize: fontSize)
        if let resolved {
            if webURL == nil
                || webURL?.host != resolved.host
                || webURL?.port != resolved.port
                || webURL?.path != resolved.path
            {
                webURL = resolved
                controller.loadedSessionId = sid
            } else if controller.loadedSessionId != sid {
                controller.switchSession(sid)
            }
        } else {
            webURL = nil
        }
    }
}

/// Narrow Equatable tab chip for a single PTY session (ARCHITECTURE.md Rule 3) with generous touch targets.
private struct TerminalSessionTabChip: View, Equatable {
    let index: Int
    let name: String
    let isMCP: Bool
    let exited: Bool
    let selected: Bool
    let onSelect: () -> Void
    let onClose: () -> Void

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.index == rhs.index
            && lhs.name == rhs.name
            && lhs.isMCP == rhs.isMCP
            && lhs.exited == rhs.exited
            && lhs.selected == rhs.selected
    }

    var body: some View {
        HStack(spacing: 2) {
            Button(action: onSelect) {
                HStack(spacing: 5) {
                    if isMCP {
                        Circle()
                            .fill(CobaltColor.collectionSet)
                            .frame(width: 6, height: 6)
                            .accessibilityLabel("opened by mcp")
                    } else if exited {
                        Circle()
                            .fill(CobaltColor.errorText)
                            .frame(width: 6, height: 6)
                    } else {
                        Circle()
                            .fill(CobaltColor.success)
                            .frame(width: 6, height: 6)
                    }

                    Text(name.lowercased())
                        .font(CobaltType.captionSmall)
                        .foregroundStyle(selected ? CobaltColor.text : CobaltColor.caption)
                        .lineLimit(1)
                }
                .padding(.leading, 10)
                .padding(.trailing, 4)
                .frame(minHeight: 34)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(CobaltColor.caption)
                    .frame(minWidth: 32, minHeight: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("close \(name)")
        }
        .padding(.trailing, 2)
        .mediaGlassCapsule(
            interactive: true,
            tint: selected ? Color.white.opacity(0.14) : Color.black.opacity(0.45)
        )
        .frame(minHeight: Metrics.hit)
    }
}

// MARK: - Weak WKScriptMessageHandler Trampoline

@MainActor
private final class WeakTerminalScriptHandler: NSObject, WKScriptMessageHandler {
    private weak var target: (any WKScriptMessageHandler)?

    init(target: any WKScriptMessageHandler) {
        self.target = target
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(userContentController, didReceive: message)
    }
}

// MARK: - Platform WKWebView Representable

#if os(iOS)
private struct TerminalWebViewRepresentable: UIViewRepresentable {
    let url: URL
    let sessionId: String
    let fontSize: Int
    let ctrlArmed: Bool
    let controller: TerminalWebController

    private static let ctrlMessageName = "cobaltTermCtrl"

    func makeCoordinator() -> Coordinator {
        Coordinator(controller: controller)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.userContentController.add(
            WeakTerminalScriptHandler(target: context.coordinator),
            name: Self.ctrlMessageName
        )

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.isOpaque = false
        webView.backgroundColor = .black
        webView.scrollView.backgroundColor = .black
        webView.scrollView.isScrollEnabled = false
        webView.scrollView.bounces = false
        webView.navigationDelegate = context.coordinator
        #if DEBUG
        webView.isInspectable = true
        #endif

        controller.webView = webView
        controller.loadedSessionId = sessionId
        context.coordinator.loadedURL = url
        context.coordinator.desiredCtrlArmed = ctrlArmed
        webView.load(URLRequest(url: url))
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        controller.webView = webView
        context.coordinator.desiredCtrlArmed = ctrlArmed
        if context.coordinator.loadedURL?.host != url.host
            || context.coordinator.loadedURL?.port != url.port
            || context.coordinator.loadedURL?.path != url.path
        {
            context.coordinator.loadedURL = url
            controller.loadedSessionId = sessionId
            webView.load(URLRequest(url: url))
        } else if controller.loadedSessionId != sessionId {
            controller.switchSession(sessionId)
        }
    }

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        _ = coordinator
        webView.configuration.userContentController.removeScriptMessageHandler(forName: Self.ctrlMessageName)
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        let controller: TerminalWebController
        var loadedURL: URL?
        var desiredCtrlArmed = false

        init(controller: TerminalWebController) {
            self.controller = controller
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            _ = (webView, navigation)
            controller.isReady = true
            controller.setCtrlArmed(desiredCtrlArmed)
            controller.fit()
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            _ = userContentController
            guard message.name == TerminalWebViewRepresentable.ctrlMessageName else { return }
            if let dict = message.body as? [String: Any], let armed = dict["armed"] as? Bool {
                controller.onCtrlArmedChanged?(armed)
            } else if let armed = message.body as? Bool {
                controller.onCtrlArmedChanged?(armed)
            }
        }
    }
}
#else
private struct TerminalWebViewRepresentable: NSViewRepresentable {
    let url: URL
    let sessionId: String
    let fontSize: Int
    let ctrlArmed: Bool
    let controller: TerminalWebController

    private static let ctrlMessageName = "cobaltTermCtrl"

    func makeCoordinator() -> Coordinator {
        Coordinator(controller: controller)
    }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.userContentController.add(
            WeakTerminalScriptHandler(target: context.coordinator),
            name: Self.ctrlMessageName
        )

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.setValue(false, forKey: "drawsBackground")
        webView.navigationDelegate = context.coordinator
        #if DEBUG
        webView.isInspectable = true
        #endif

        controller.webView = webView
        controller.loadedSessionId = sessionId
        context.coordinator.loadedURL = url
        context.coordinator.desiredCtrlArmed = ctrlArmed
        webView.load(URLRequest(url: url))
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        controller.webView = webView
        context.coordinator.desiredCtrlArmed = ctrlArmed
        if context.coordinator.loadedURL?.host != url.host
            || context.coordinator.loadedURL?.port != url.port
            || context.coordinator.loadedURL?.path != url.path
        {
            context.coordinator.loadedURL = url
            controller.loadedSessionId = sessionId
            webView.load(URLRequest(url: url))
        } else if controller.loadedSessionId != sessionId {
            controller.switchSession(sessionId)
        }
    }

    static func dismantleNSView(_ webView: WKWebView, coordinator: Coordinator) {
        _ = coordinator
        webView.configuration.userContentController.removeScriptMessageHandler(forName: Self.ctrlMessageName)
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        let controller: TerminalWebController
        var loadedURL: URL?
        var desiredCtrlArmed = false

        init(controller: TerminalWebController) {
            self.controller = controller
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            _ = (webView, navigation)
            controller.isReady = true
            controller.setCtrlArmed(desiredCtrlArmed)
            controller.fit()
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            _ = userContentController
            guard message.name == TerminalWebViewRepresentable.ctrlMessageName else { return }
            if let dict = message.body as? [String: Any], let armed = dict["armed"] as? Bool {
                controller.onCtrlArmedChanged?(armed)
            } else if let armed = message.body as? Bool {
                controller.onCtrlArmedChanged?(armed)
            }
        }
    }
}
#endif

// MARK: - Zero-WebView Preview Fallback Console

/// Pure SwiftUI console fallback shown when `PreviewUnkernelRuntime` has no live loopback server.
private struct PreviewTerminalConsole: View {
    let store: UnkernelStore
    let sessionId: String
    let fontSize: Int

    @State private var output = ""
    @State private var seq: UInt64 = 0
    @State private var draft = ""

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                Text(output.isEmpty ? "preview linux shell attached (\(sessionId))\n" : output)
                    .font(Font.cobalt(CGFloat(fontSize)))
                    .foregroundStyle(Color(hex: 0xe8e8ec))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .padding(12)
            }
            Divider().overlay(CobaltColor.hairline)
            HStack(spacing: 8) {
                Text("$")
                    .font(Font.cobalt(CGFloat(fontSize), .semibold))
                    .foregroundStyle(CobaltColor.success)
                TextField("command", text: $draft)
                    .font(Font.cobalt(CGFloat(fontSize)))
                    .foregroundStyle(CobaltColor.text)
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .autocorrectionDisabled()
                    .onSubmit {
                        let cmd = draft
                        draft = ""
                        Task {
                            try? await store.writePTY(sessionId: sessionId, text: cmd + "\n")
                            await pollOnce()
                        }
                    }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(hex: 0x0c0c0e))
        }
        .background(Color.black)
        .task(id: sessionId) {
            output = ""
            seq = 0
            while !Task.isCancelled {
                await pollOnce()
                try? await Task.sleep(for: .milliseconds(350))
            }
        }
    }

    private func pollOnce() async {
        guard let read = try? await store.readPTY(sessionId: sessionId, sinceSeq: seq) else { return }
        if !read.strippedText.isEmpty {
            output += read.strippedText
        }
        seq = read.nextSeq
    }
}
