import CobaltKit
import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI

// Apple TV Account & Sign-In screen:
// 1. Primary flow: QR Code Device Pairing (`DevicePairingClient` -> `POST /auth/extension/begin` + `/poll`),
//    which mints a real `kind = 'session'` token when approved from iPhone/Mac behind Cloudflare Access.
//    That unlocks BOTH Capystore Stage Wallpaper (`GET /stage`) AND Twitch Followed Live Channels
//    (`GET /stage/twitch/session`).
// 2. Fallback: enter a Capystore API Key or custom server URL via Siri Remote / iPhone Continuity Keyboard.

struct TVAccountScreen: View {
    let appModel: AppModel
    let isSignedIn: Bool
    let onSignedIn: () -> Void
    let onSignedOut: () -> Void

    @State private var pairingState: PairingState = .idle
    @State private var qrImage: CGImage?
    @State private var pairingTask: Task<Void, Never>?

    @State private var showKeySheet = false
    @State private var keyInput = ""
    @State private var keyError: String?

    @State private var showServerSheet = false
    @State private var serverInput = ""
    @State private var serverError: String?

    private enum PairingState: Equatable {
        case idle
        case starting
        case awaitingApproval(matchCode: String, expiresAt: Date)
        case expired
        case failed(String)
    }

    var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 40) {
                header

                if isSignedIn {
                    signedInCard
                } else {
                    qrSignInCard
                }

                serverCard
            }
            .padding(.horizontal, 80)
            .padding(.top, 44)
            .padding(.bottom, 80)
        }
        .background(TVColor.bg.ignoresSafeArea())
        .onAppear {
            if !isSignedIn && pairingState == .idle {
                startPairing()
            }
        }
        .onDisappear {
            pairingTask?.cancel()
            pairingTask = nil
        }
        .sheet(isPresented: $showKeySheet) {
            apiKeySheet
        }
        .sheet(isPresented: $showServerSheet) {
            serverSheet
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Account")
                .font(TVFont.mono(44, weight: .semibold))
                .foregroundStyle(TVColor.text)
            Text("Sign in once to unlock your Capystore Stage wallpaper and live followed Twitch channels.")
                .font(TVFont.mono(21))
                .foregroundStyle(TVColor.caption)
        }
    }

    // MARK: - QR Code Pairing Card

    private var qrSignInCard: some View {
        HStack(alignment: .center, spacing: 56) {
            qrContainer

            VStack(alignment: .leading, spacing: 20) {
                Text("Sign in with iPhone or Mac")
                    .font(TVFont.mono(32, weight: .semibold))
                    .foregroundStyle(TVColor.text)

                VStack(alignment: .leading, spacing: 12) {
                    stepRow(number: "1", text: "Point your iPhone camera at the QR code.")
                    stepRow(number: "2", text: "Confirm the 8-character code matches on your phone.")
                    stepRow(number: "3", text: "Tap Approve — Apple TV signs in automatically.")
                }

                switch pairingState {
                case .awaitingApproval(let code, _):
                    HStack(spacing: 16) {
                        Text("MATCH CODE")
                            .font(TVFont.mono(17, weight: .semibold))
                            .foregroundStyle(TVColor.caption)
                        Text(code)
                            .font(TVFont.mono(32, weight: .semibold))
                            .foregroundStyle(TVColor.focus)
                            .tracking(3)
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 14)
                    .background(TVColor.elevated, in: RoundedRectangle(cornerRadius: 16, style: .continuous))

                case .starting:
                    HStack(spacing: 14) {
                        ProgressView()
                        Text("Generating pairing code…")
                            .font(TVFont.mono(20))
                            .foregroundStyle(TVColor.caption)
                    }

                case .expired:
                    Text("Code expired. Generate a fresh QR code to continue.")
                        .font(TVFont.mono(20))
                        .foregroundStyle(TVColor.warning)

                case .failed(let msg):
                    Text(msg)
                        .font(TVFont.mono(20))
                        .foregroundStyle(TVColor.error)

                case .idle:
                    EmptyView()
                }

                HStack(spacing: 18) {
                    Button {
                        startPairing()
                    } label: {
                        Label("New QR Code", systemImage: "arrow.clockwise")
                            .font(TVFont.mono(20, weight: .semibold))
                            .padding(.horizontal, 26)
                            .padding(.vertical, 14)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(TVColor.focus)

                    Button {
                        keyInput = ""
                        keyError = nil
                        showKeySheet = true
                    } label: {
                        Label("Enter API Key", systemImage: "key.fill")
                            .font(TVFont.mono(20, weight: .medium))
                            .padding(.horizontal, 26)
                            .padding(.vertical, 14)
                    }
                    .buttonStyle(.bordered)
                }
                .padding(.top, 8)
            }

            Spacer(minLength: 0)
        }
        .padding(44)
        .background(TVColor.surface, in: RoundedRectangle(cornerRadius: 30, style: .continuous))
    }

    private var qrContainer: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(Color.white)
                .frame(width: 340, height: 340)

            if let qrImage {
                Image(decorative: qrImage, scale: 1)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 296, height: 296)
            } else {
                ProgressView()
                    .tint(.black)
                    .scaleEffect(1.4)
            }
        }
    }

    private func stepRow(number: String, text: String) -> some View {
        HStack(spacing: 14) {
            Text(number)
                .font(TVFont.mono(18, weight: .bold))
                .foregroundStyle(.black)
                .frame(width: 34, height: 34)
                .background(TVColor.focus, in: Circle())
            Text(text)
                .font(TVFont.mono(21))
                .foregroundStyle(TVColor.text)
        }
    }

    // MARK: - Signed-In Status Card

    private var signedInCard: some View {
        VStack(alignment: .leading, spacing: 26) {
            HStack(spacing: 16) {
                Image(systemName: "checkmark.seal.fill")
                    .font(.system(size: 40))
                    .foregroundStyle(TVColor.success)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Signed in to Capystore")
                        .font(TVFont.mono(30, weight: .semibold))
                        .foregroundStyle(TVColor.text)
                    Text(appModel.capabilities.keyName ?? appModel.settings.serverURL.host(percentEncoded: false) ?? "Connected")
                        .font(TVFont.mono(20))
                        .foregroundStyle(TVColor.caption)
                }
                Spacer()
                Button(role: .destructive) {
                    signOut()
                } label: {
                    Label("Sign Out", systemImage: "rectangle.portrait.and.arrow.right")
                        .font(TVFont.mono(20, weight: .semibold))
                        .padding(.horizontal, 26)
                        .padding(.vertical, 14)
                }
                .buttonStyle(.bordered)
            }

            Divider().overlay(Color.white.opacity(0.08))

            HStack(spacing: 48) {
                statusMetric(
                    title: "STAGE WALLPAPER",
                    value: appModel.capabilities.stage ? "Ready" : "Unavailable",
                    color: appModel.capabilities.stage ? TVColor.success : TVColor.warning
                )
                statusMetric(
                    title: "TWITCH FOLLOWING",
                    value: twitchStatusText,
                    color: appModel.twitch.session?.connected == true ? TVColor.twitch : TVColor.caption
                )
                statusMetric(
                    title: "LIVE CHANNELS",
                    value: "\(appModel.twitch.following.count) live",
                    color: TVColor.text
                )
            }

            HStack(spacing: 18) {
                Button {
                    Task {
                        await appModel.refreshServer()
                        await appModel.stage.load()
                        await appModel.twitch.load(force: true)
                    }
                } label: {
                    Label("Sync Now", systemImage: "arrow.triangle.2.circlepath")
                        .font(TVFont.mono(20, weight: .semibold))
                        .padding(.horizontal, 26)
                        .padding(.vertical, 14)
                }
                .buttonStyle(.borderedProminent)
                .tint(TVColor.focus)

                Button {
                    appModel.twitch.syncGlobalEmotes(force: true)
                } label: {
                    Label("Refresh 7TV Global Emotes", systemImage: "face.smiling")
                        .font(TVFont.mono(20, weight: .medium))
                        .padding(.horizontal, 26)
                        .padding(.vertical, 14)
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(40)
        .background(TVColor.surface, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
    }

    private var twitchStatusText: String {
        if let login = appModel.twitch.session?.displayName ?? appModel.twitch.session?.login,
           appModel.twitch.session?.connected == true {
            return "@\(login)"
        }
        return appModel.twitch.sessionLoaded ? "Not connected in Studio" : "Checking…"
    }

    private func statusMetric(title: String, value: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(TVFont.mono(16, weight: .semibold))
                .foregroundStyle(TVColor.caption)
            Text(value)
                .font(TVFont.mono(24, weight: .semibold))
                .foregroundStyle(color)
        }
    }

    // MARK: - Server Card

    private var serverCard: some View {
        HStack(spacing: 24) {
            VStack(alignment: .leading, spacing: 6) {
                Text("SERVER")
                    .font(TVFont.mono(16, weight: .semibold))
                    .foregroundStyle(TVColor.caption)
                Text(appModel.settings.serverURL.absoluteString)
                    .font(TVFont.mono(22))
                    .foregroundStyle(TVColor.text)
            }
            Spacer()
            Button {
                serverInput = appModel.settings.serverURL.absoluteString
                serverError = nil
                showServerSheet = true
            } label: {
                Label("Change Server", systemImage: "server.rack")
                    .font(TVFont.mono(19, weight: .medium))
                    .padding(.horizontal, 24)
                    .padding(.vertical, 12)
            }
            .buttonStyle(.bordered)
        }
        .padding(32)
        .background(TVColor.surface, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }

    // MARK: - Sheets

    private var apiKeySheet: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 26) {
                Text("Paste a Capystore API key (from Settings → Account → Keys for tools). Note: QR Code sign-in is recommended because it also enables your Twitch Followed Live Channels.")
                    .font(TVFont.mono(20))
                    .foregroundStyle(TVColor.caption)
                SecureField("API key…", text: $keyInput)
                    .font(TVFont.mono(24))
                if let keyError {
                    Text(keyError)
                        .font(TVFont.mono(19))
                        .foregroundStyle(TVColor.error)
                }
                Button {
                    Task { await submitAPIKey() }
                } label: {
                    Label("Save API Key", systemImage: "checkmark")
                        .font(TVFont.mono(22, weight: .semibold))
                        .padding(.horizontal, 30)
                        .padding(.vertical, 14)
                }
                .buttonStyle(.borderedProminent)
                .tint(TVColor.focus)
                Spacer()
            }
            .padding(60)
            .background(TVColor.bg.ignoresSafeArea())
            .navigationTitle("Enter API Key")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark") { showKeySheet = false }
                }
            }
        }
    }

    private var serverSheet: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 26) {
                Text("Capystore API server URL")
                    .font(TVFont.mono(20))
                    .foregroundStyle(TVColor.caption)
                TextField("https://api.capybaraharmony.com", text: $serverInput)
                    .font(TVFont.mono(24))
                if let serverError {
                    Text(serverError)
                        .font(TVFont.mono(19))
                        .foregroundStyle(TVColor.error)
                }
                HStack(spacing: 18) {
                    Button {
                        Task { await submitServer() }
                    } label: {
                        Label("Save Server", systemImage: "checkmark")
                            .font(TVFont.mono(22, weight: .semibold))
                            .padding(.horizontal, 30)
                            .padding(.vertical, 14)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(TVColor.focus)

                    Button {
                        appModel.settings.resetServer()
                        showServerSheet = false
                        Task { await appModel.refreshServer() }
                    } label: {
                        Label("Reset to Default", systemImage: "arrow.counterclockwise")
                            .font(TVFont.mono(20))
                            .padding(.horizontal, 24)
                            .padding(.vertical, 14)
                    }
                    .buttonStyle(.bordered)
                }
                Spacer()
            }
            .padding(60)
            .background(TVColor.bg.ignoresSafeArea())
            .navigationTitle("Server URL")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark") { showServerSheet = false }
                }
            }
        }
    }

    // MARK: - Pairing Logic

    private func startPairing() {
        pairingTask?.cancel()
        qrImage = nil
        pairingState = .starting
        let apiBase = appModel.settings.serverURL
        let startedAt = ContinuousClock.now
        TVAnalytics.event("tv_pairing_started", values: ["method": .string("qr")])
        Telemetry.log(.info, .app, "tv pairing started", data: ["method": .string("qr")])

        pairingTask = Task {
            let client = DevicePairingClient(apiBase: apiBase)
            do {
                let start = try await client.begin()
                guard !Task.isCancelled else { return }
                let rendered = await Task.detached(priority: .userInitiated) {
                    Self.renderQRCode(from: start.approveURL.absoluteString)
                }.value
                guard !Task.isCancelled else { return }
                qrImage = rendered
                pairingState = .awaitingApproval(matchCode: start.matchCode, expiresAt: start.expiresAt)

                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(start.pollInterval))
                    guard !Task.isCancelled else { return }
                    if Date() >= start.expiresAt {
                        pairingState = .expired
                        TVAnalytics.event("tv_pairing_failed", values: [
                            "method": .string("qr"),
                            "reason": .string("expired"),
                        ])
                        Telemetry.log(.warn, .app, "tv pairing expired")
                        return
                    }
                    let poll = try await client.poll(start)
                    guard !Task.isCancelled else { return }
                    switch poll {
                    case .pending:
                        continue
                    case .expired:
                        pairingState = .expired
                        TVAnalytics.event("tv_pairing_failed", values: [
                            "method": .string("qr"),
                            "reason": .string("expired"),
                        ])
                        Telemetry.log(.warn, .app, "tv pairing expired")
                        return
                    case .approved(let key, _):
                        try await appModel.setAPIKey(pasted: key)
                        TVAnalytics.sync(model: appModel)
                        let elapsedMs = Self.elapsedMilliseconds(since: startedAt)
                        TVAnalytics.event("tv_pairing_completed", values: [
                            "method": .string("qr"),
                            "duration_ms": .int(elapsedMs),
                        ])
                        Telemetry.log(.info, .app, "tv pairing completed", data: [
                            "method": .string("qr"),
                            "duration_ms": .int(elapsedMs),
                        ])
                        await appModel.twitch.load(force: true)
                        pairingState = .idle
                        onSignedIn()
                        return
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                let reason = Self.pairingErrorReason(error)
                TVAnalytics.event("tv_pairing_failed", values: [
                    "method": .string("qr"),
                    "reason": .string(reason),
                ])
                Telemetry.log(.warn, .app, "tv pairing failed", data: [
                    "method": .string("qr"),
                    "reason": .string(reason),
                ])
                pairingState = .failed("Could not start pairing. Check your network and try again.")
            }
        }
    }

    private func submitAPIKey() async {
        do {
            try await appModel.setAPIKey(pasted: keyInput)
            TVAnalytics.sync(model: appModel)
            TVAnalytics.event("tv_pairing_completed", values: ["method": .string("api_key")])
            Telemetry.log(.info, .app, "tv pairing completed", data: ["method": .string("api_key")])
            showKeySheet = false
            keyInput = ""
            keyError = nil
            await appModel.twitch.load(force: true)
            onSignedIn()
        } catch {
            let reason = Self.pairingErrorReason(error)
            TVAnalytics.event("tv_pairing_failed", values: [
                "method": .string("api_key"),
                "reason": .string(reason),
            ])
            Telemetry.log(.warn, .app, "tv api key rejected", data: ["reason": .string(reason)])
            keyError = "That does not look like a valid Capystore API key."
        }
    }

    private static func elapsedMilliseconds(since start: ContinuousClock.Instant) -> Int {
        let elapsed = start.duration(to: .now)
        let (seconds, attoseconds) = elapsed.components
        return max(0, Int(seconds * 1000) + Int(attoseconds / 1_000_000_000_000_000))
    }

    private static func pairingErrorReason(_ error: any Error) -> String {
        if let keyErr = error as? KeyInputError {
            switch keyErr {
            case .notAKey: return "invalid_key"
            case .couldNotSave: return "keychain_save_failed"
            }
        }
        let ns = error as NSError
        return TVAnalytics.sanitizedReason("\(ns.domain):\(ns.code)")
    }

    private func submitServer() async {
        do {
            try await appModel.setServer(pasted: serverInput)
            showServerSheet = false
            serverError = nil
            if !isSignedIn { startPairing() }
        } catch {
            serverError = "Enter a valid https:// server URL."
        }
    }

    private func signOut() {
        pairingTask?.cancel()
        pairingTask = nil
        appModel.settings.clearAPIKey()
        Task {
            await appModel.refreshServer()
            onSignedOut()
            startPairing()
        }
    }

    nonisolated private static func renderQRCode(from text: String) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 12, y: 12))
        let context = CIContext()
        return context.createCGImage(scaled, from: scaled.extent)
    }
}
