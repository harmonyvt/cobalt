import Foundation
import Testing
@testable import CobaltKit

@Suite("UnkernelLLM Core Wiring & Settings Persistence Tests")
struct UnkernelLLMWiringTests {
    private actor StubAppleBackend: UnkernelAppleModelBackend {
        private let currentStatus: UnkernelAppleModelStatus

        init(status: UnkernelAppleModelStatus) {
            self.currentStatus = status
        }

        func status() async -> UnkernelAppleModelStatus {
            currentStatus
        }

        nonisolated func streamCompletion(_ request: OpenAIChatCompletionRequest) -> AsyncThrowingStream<OpenAIStreamEvent, Error> {
            _ = request
            return AsyncThrowingStream { continuation in
                continuation.yield(.contentDelta("ok"))
                continuation.yield(.finish(reason: "stop"))
                continuation.finish()
            }
        }
    }

    @Test func applyLLMSettingsStartsServerSyncsFxPreservingCloudKeysAndUpdatesStatus() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("unkernel-llm-wiring-\(UUID().uuidString)", isDirectory: true)
        let resourcesDir = base.appendingPathComponent("resources", isDirectory: true)
        let ioDir = base.appendingPathComponent("io", isDirectory: true)
        let libDir = base.appendingPathComponent("library", isDirectory: true)
        try FileManager.default.createDirectory(at: resourcesDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let bridge = try UnkernelNinePBridge(ioRootURL: ioDir, libraryRootURL: libDir)

        // Pre-seed /mnt/io/.fx/settings.json with an existing cloud provider key and custom setting
        let existingJSON = """
        {
          "provider": "anthropic",
          "theme": "tokyo-night",
          "models": {
            "anthropic": "claude-sonnet-4-6"
          },
          "providers": {
            "anthropic": {
              "protocol": "anthropic-messages",
              "base_url": "https://api.anthropic.com",
              "auth": {
                "type": "api_key",
                "api_key": "sk-ant-keep-me"
              }
            }
          }
        }
        """
        let fxSettingsURL = FxSettingsWriter.settingsFileURL(workspaceRoot: ioDir)
        try FileManager.default.createDirectory(at: fxSettingsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(existingJSON.utf8).write(to: fxSettingsURL, options: [.atomic])

        let loopback = UnkernelLoopbackServer(resourcesRoot: resourcesDir, nineP: bridge)
        let runtime = PreviewUnkernelRuntime(loopbackServer: loopback, requiresInstalledRootfsImage: false)
        let engine = UnkernelEngine(runtime: runtime, nineP: bridge, autoRegisterLifecycle: false)

        let appleStatus = UnkernelAppleModelStatus(
            available: true,
            reason: nil,
            variantName: "AFM 3 Core Advanced",
            contextSize: 8192,
            supportsToolCalling: true,
            supportsVision: true
        )
        let llmServer = UnkernelLLMServer(appleBackend: StubAppleBackend(status: appleStatus))
        defer { Task { await llmServer.stop() } }

        let store = await MainActor.run {
            let s = UnkernelStore(engine: engine, llmServer: llmServer)
            s.startObserving()
            return s
        }
        defer { Task { @MainActor in store.stopObserving() } }

        let lanURL = try #require(URL(string: "http://192.168.1.5:11434/v1"))
        await store.applyLLMSettings(
            preset: .appleLocal,
            lanBaseURL: lanURL,
            lanModelName: "qwen3-coder:30b",
            lanAPIKey: "lan-secret-token"
        )

        let status = await MainActor.run { store.llmStatus }
        #expect(status.running)
        #expect(status.port > 0)
        #expect(status.appleStatus == appleStatus)
        #expect(status.lanBaseURL == lanURL)
        #expect(status.lanModelName == "qwen3-coder:30b")

        #expect(await engine.currentLLMProxyPort() == status.port)
        #expect(await loopback.currentLLMProxyPort() == status.port)

        // Verify /mnt/io/.fx/settings.json updated with apple-local & mac-lan while preserving anthropic key
        let written = try await Task.detached {
            try FxSettingsWriter.readSettings(workspaceRoot: ioDir)
        }.value
        let root = try #require(written)
        #expect(root["provider"]?.stringValue == "apple-local")
        #expect(root["theme"]?.stringValue == "tokyo-night")
        #expect(root["models"]?.objectValue?["apple-local"]?.stringValue == "apple-on-device-advanced")
        #expect(root["models"]?.objectValue?["anthropic"]?.stringValue == "claude-sonnet-4-6")

        let providers = try #require(root["providers"]?.objectValue)
        #expect(providers["anthropic"]?.objectValue?["auth"]?.objectValue?["api_key"]?.stringValue == "sk-ant-keep-me")
        #expect(providers["apple-local"]?.objectValue?["base_url"]?.stringValue == "http://127.0.0.1:11435/apple/v1")
        #expect(providers["mac-lan"]?.objectValue?["base_url"]?.stringValue == "http://127.0.0.1:11435/lan/v1")

        // Verify desiredTerminalSection handoff signal works cleanly on MainActor
        await MainActor.run {
            #expect(store.desiredTerminalSection == nil)
            store.desiredTerminalSection = "chat"
            #expect(store.desiredTerminalSection == "chat")
            store.desiredTerminalSection = nil
            #expect(store.desiredTerminalSection == nil)
        }
    }

    @Test func applyLLMSettingsStopsServerWhenCloudPresetWithNoLANAndUnavailableAppleModel() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("unkernel-llm-cloud-stop-\(UUID().uuidString)", isDirectory: true)
        let ioDir = base.appendingPathComponent("io", isDirectory: true)
        let libDir = base.appendingPathComponent("library", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let bridge = try UnkernelNinePBridge(ioRootURL: ioDir, libraryRootURL: libDir)
        let runtime = PreviewUnkernelRuntime()
        let engine = UnkernelEngine(runtime: runtime, nineP: bridge, autoRegisterLifecycle: false)
        let llmServer = UnkernelLLMServer(
            appleBackend: UnavailableAppleModelBackend(reason: "Unavailable in test")
        )
        defer { Task { await llmServer.stop() } }

        let store = await MainActor.run { UnkernelStore(engine: engine, llmServer: llmServer) }

        // Start via macLan preset first
        await store.applyLLMSettings(
            preset: .macLan,
            lanBaseURL: URL(string: "http://192.168.1.9:11434/v1"),
            lanModelName: "qwen3-coder:30b",
            lanAPIKey: nil
        )
        #expect(await MainActor.run { store.llmStatus.running })
        #expect(await engine.currentLLMProxyPort() != nil)

        // Switching to cloud with no LAN URL and unavailable Apple model stops the server and clears port
        await store.applyLLMSettings(
            preset: .cloud,
            lanBaseURL: nil,
            lanModelName: "qwen3-coder:30b",
            lanAPIKey: nil
        )
        #expect(await MainActor.run { !store.llmStatus.running })
        #expect(await engine.currentLLMProxyPort() == nil)
    }

    @Test func engineBootAndOpenACPEnsureGuestLLMRelayAndPassRootHomeEnv() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("unkernel-relay-acp-\(UUID().uuidString)", isDirectory: true)
        let ioDir = base.appendingPathComponent("io", isDirectory: true)
        let libDir = base.appendingPathComponent("library", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let bridge = try UnkernelNinePBridge(ioRootURL: ioDir, libraryRootURL: libDir)
        let runtime = PreviewUnkernelRuntime()
        let engine = UnkernelEngine(runtime: runtime, nineP: bridge, autoRegisterLifecycle: false)

        await engine.setLLMProxyPort(54321)
        _ = try await engine.boot()

        // Boot schedules async relay warmup instead of blocking synchronously on boot.
        let acpInfo = try await engine.openACP()
        let openCall = try #require(await runtime.acpOpenCalls.first)
        #expect(openCall.cmd == "/usr/local/bin/fx")
        #expect(openCall.args == ["acp"])
        let env = await runtime.acpOpenEnvs[acpInfo.sessionId] ?? nil
        #expect(env?["HOME"] == "/root")

        // Coalesced single relay exec after openACP (subsequent calls reuse ready state).
        let cmdsAfterFirstACP = await runtime.execCommands
        #expect(cmdsAfterFirstACP.count == 1)
        let relayCmd = try #require(cmdsAfterFirstACP.first)
        #expect(relayCmd.contains("/tmp/cobalt-llm-relay.pid"))
        #expect(relayCmd.contains("11435"))
        #expect(relayCmd.contains("cobalt-llm.internal"))
        #expect(relayCmd.contains("/dev/null"))
        #expect(relayCmd.contains("SO_LINGER"))
        #expect(relayCmd.contains("connect_ex"))
        #expect(relayCmd.contains("python3_missing"))

        // Second ensureGuestLLMRelay / openACP does not re-exec once ready.
        await engine.ensureGuestLLMRelay()
        #expect(await runtime.execCommands.count == 1)

        try await engine.closeACP(sessionId: acpInfo.sessionId)
    }

    @MainActor
    @Test func settingsUnkernelLLMAndKeepScreenAwakeRoundTrip() throws {
        let suiteName = "cobalt.test.unkernel.llm.settings.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = Settings(defaults: defaults, keychain: .memory())

        // Verify defaults
        #expect(settings.unkernelLLMPreset == .appleLocal)
        #expect(settings.unkernelLANLLMURL == "")
        #expect(settings.unkernelLANLLMModel == "qwen3-coder:30b")
        #expect(settings.unkernelKeepScreenAwake == true)

        // Mutate all 4 settings
        settings.unkernelLLMPreset = .macLan
        settings.unkernelLANLLMURL = "http://192.168.1.42:11434/v1"
        settings.unkernelLANLLMModel = "mlx-community/Qwen3-Coder-30B-4bit"
        settings.unkernelKeepScreenAwake = false

        // Verify underlying UserDefaults keys
        #expect(defaults.string(forKey: "unkernel.llm.preset") == "mac-lan")
        #expect(defaults.string(forKey: "unkernel.llm.lanURL") == "http://192.168.1.42:11434/v1")
        #expect(defaults.string(forKey: "unkernel.llm.lanModel") == "mlx-community/Qwen3-Coder-30B-4bit")
        #expect(defaults.object(forKey: "unkernel.keepScreenAwake") as? Bool == false)

        // Verify fresh Settings instance reads persisted values identically
        let reloaded = Settings(defaults: defaults, keychain: .memory())
        #expect(reloaded.unkernelLLMPreset == .macLan)
        #expect(reloaded.unkernelLANLLMURL == "http://192.168.1.42:11434/v1")
        #expect(reloaded.unkernelLANLLMModel == "mlx-community/Qwen3-Coder-30B-4bit")
        #expect(reloaded.unkernelKeepScreenAwake == false)

        // Verify cloud preset round-trip too
        reloaded.unkernelLLMPreset = .cloud
        let reloadedAgain = Settings(defaults: defaults, keychain: .memory())
        #expect(reloadedAgain.unkernelLLMPreset == .cloud)
        #expect(defaults.string(forKey: "unkernel.llm.preset") == "cloud")
    }
}
