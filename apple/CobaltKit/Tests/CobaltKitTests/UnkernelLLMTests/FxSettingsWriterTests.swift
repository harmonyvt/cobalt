import Foundation
import Testing
@testable import CobaltKit

@Suite("UnkernelLLM FxSettingsWriter Merge & Preservation Tests")
struct UnkernelLLMFxSettingsWriterTests {
    private static let sampleAppleStatus = UnkernelAppleModelStatus(
        available: true,
        reason: nil,
        variantName: "AFM 3 Core Advanced",
        contextSize: 8192,
        supportsToolCalling: true,
        supportsVision: true
    )

    private func makeTempWorkspace() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fx-settings-writer-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func createsSettingsJSONFromScratchWithAppleLocalAndMacLanProviders() throws {
        let workspace = try makeTempWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace) }

        let config = FxSettingsWriter.Configuration(
            appleStatus: Self.sampleAppleStatus,
            lanModelName: "qwen3-coder:30b",
            lanContextWindow: 32768,
            lanSupportsToolUse: true,
            lanSupportsVision: false,
            activePreset: .appleLocal
        )

        let writtenURL = try FxSettingsWriter.writeSettings(workspaceRoot: workspace, configuration: config)
        #expect(writtenURL.path.hasSuffix("/.fx/settings.json"))
        #expect(FileManager.default.fileExists(atPath: writtenURL.path))

        let root = try #require(try FxSettingsWriter.readSettings(workspaceRoot: workspace))
        #expect(root["provider"]?.stringValue == "apple-local")
        #expect(root["models"]?.objectValue?["apple-local"]?.stringValue == "apple-on-device-advanced")

        let providers = try #require(root["providers"]?.objectValue)
        let apple = try #require(providers["apple-local"]?.objectValue)
        #expect(apple["protocol"]?.stringValue == "openai-chat-completions")
        #expect(apple["base_url"]?.stringValue == "http://127.0.0.1:11435/apple/v1")
        #expect(apple["auth"]?.objectValue?["type"]?.stringValue == "none")

        let appleMeta = try #require(apple["model_metadata"]?.objectValue?["apple-on-device-advanced"]?.objectValue)
        #expect(appleMeta["context_window"]?.intValue == 16384)
        #expect(appleMeta["supports_tool_use"]?.boolValue == true)
        #expect(appleMeta["supports_vision"]?.boolValue == true)

        let lan = try #require(providers["mac-lan"]?.objectValue)
        #expect(lan["protocol"]?.stringValue == "openai-chat-completions")
        #expect(lan["base_url"]?.stringValue == "http://127.0.0.1:11435/lan/v1")
        #expect(lan["auth"]?.objectValue?["type"]?.stringValue == "none")

        let lanMeta = try #require(lan["model_metadata"]?.objectValue?["qwen3-coder:30b"]?.objectValue)
        #expect(lanMeta["context_window"]?.intValue == 32768)
        #expect(lanMeta["supports_tool_use"]?.boolValue == true)
        #expect(lanMeta["supports_vision"]?.boolValue == false)
    }

    @Test func mergesWithoutClobberingExistingAnthropicAndOpenRouterKeys() throws {
        let workspace = try makeTempWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace) }

        let existingJSON = """
        {
          "provider": "anthropic",
          "theme": "tokyo-night",
          "models": {
            "anthropic": "claude-sonnet-4-6",
            "openrouter": "anthropic/claude-sonnet-4.6"
          },
          "providers": {
            "anthropic": {
              "protocol": "anthropic-messages",
              "base_url": "https://api.anthropic.com",
              "auth": {
                "type": "api_key",
                "api_key": "sk-ant-secret-keep-me"
              }
            },
            "openrouter": {
              "protocol": "openai-chat-completions",
              "base_url": "https://openrouter.ai/api/v1",
              "auth": {
                "type": "bearer",
                "token": "sk-or-secret-keep-me"
              }
            }
          }
        }
        """

        let fileURL = FxSettingsWriter.settingsFileURL(workspaceRoot: workspace)
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(existingJSON.utf8).write(to: fileURL, options: [.atomic])

        // Merge with activePreset == nil: adds apple-local & mac-lan while preserving active provider & all keys
        let config = FxSettingsWriter.Configuration(
            appleStatus: UnkernelAppleModelStatus(
                available: true,
                variantName: "AFM 3 Core",
                contextSize: 4096,
                supportsToolCalling: true,
                supportsVision: true
            ),
            lanModelName: "mlx-community/Qwen3-Coder-30B-4bit",
            activePreset: nil
        )
        try FxSettingsWriter.writeSettings(workspaceRoot: workspace, configuration: config)

        let root = try #require(try FxSettingsWriter.readSettings(workspaceRoot: workspace))
        #expect(root["provider"]?.stringValue == "anthropic")
        #expect(root["theme"]?.stringValue == "tokyo-night")
        #expect(root["models"]?.objectValue?["anthropic"]?.stringValue == "claude-sonnet-4-6")
        #expect(root["models"]?.objectValue?["openrouter"]?.stringValue == "anthropic/claude-sonnet-4.6")

        let providers = try #require(root["providers"]?.objectValue)
        #expect(providers["anthropic"]?.objectValue?["auth"]?.objectValue?["api_key"]?.stringValue == "sk-ant-secret-keep-me")
        #expect(providers["openrouter"]?.objectValue?["auth"]?.objectValue?["token"]?.stringValue == "sk-or-secret-keep-me")

        let apple = try #require(providers["apple-local"]?.objectValue)
        #expect(apple["model_metadata"]?.objectValue?["apple-on-device"]?.objectValue?["context_window"]?.intValue == 16384)

        let lan = try #require(providers["mac-lan"]?.objectValue)
        #expect(lan["model_metadata"]?.objectValue?["mlx-community/Qwen3-Coder-30B-4bit"]?.objectValue?["context_window"]?.intValue == 32768)

        // Switching preset to macLan updates active provider without deleting cloud keys
        var lanConfig = config
        lanConfig.activePreset = .macLan
        try FxSettingsWriter.writeSettings(workspaceRoot: workspace, configuration: lanConfig)

        let afterLan = try #require(try FxSettingsWriter.readSettings(workspaceRoot: workspace))
        #expect(afterLan["provider"]?.stringValue == "mac-lan")
        #expect(afterLan["models"]?.objectValue?["mac-lan"]?.stringValue == "mlx-community/Qwen3-Coder-30B-4bit")
        #expect(afterLan["models"]?.objectValue?["anthropic"]?.stringValue == "claude-sonnet-4-6")
        #expect(afterLan["providers"]?.objectValue?["anthropic"]?.objectValue?["auth"]?.objectValue?["api_key"]?.stringValue == "sk-ant-secret-keep-me")

        // Switching preset back to cloud restores a cloud provider cleanly
        var cloudConfig = config
        cloudConfig.activePreset = .cloud
        try FxSettingsWriter.writeSettings(workspaceRoot: workspace, configuration: cloudConfig)

        let afterCloud = try #require(try FxSettingsWriter.readSettings(workspaceRoot: workspace))
        #expect(afterCloud["provider"]?.stringValue == "anthropic")
    }
}
