import Foundation

/// Off-main helper that safely creates or merges `/mnt/io/.fx/settings.json` inside the Unkernel
/// workspace with `apple-local`, `on-device-mlx`, `mac-lan`, and `cloud-proxy` provider definitions
/// while preserving all existing manual user cloud API keys, custom providers, and unrelated settings.
public enum FxSettingsWriter: Sendable {
    public static let defaultProxyBaseURL = "http://127.0.0.1:11435"
    public static let appleLocalProviderKey = "apple-local"
    public static let onDeviceMLXProviderKey = "on-device-mlx"
    public static let macLanProviderKey = "mac-lan"
    public static let cloudProxyProviderKey = "cloud-proxy"

    public struct Configuration: Sendable, Equatable {
        /// Guest-side loopback URL forwarded via Wisp to `UnkernelLLMServer` (default: `http://127.0.0.1:11435`).
        public var proxyBaseURL: String
        /// Live on-device Apple `FoundationModels` capability snapshot.
        public var appleStatus: UnkernelAppleModelStatus
        /// Live downloaded on-device MLX model capability snapshot.
        public var mlxStatus: UnkernelLocalMLXStatus
        /// Live host-proxied cloud provider capability snapshot (never contains raw API keys).
        public var cloudStatus: UnkernelCloudStatus
        /// Active model identifier for the Mac / LAN server (e.g. `qwen3-coder:30b`).
        public var lanModelName: String
        /// Context window advertised in `fx` metadata for `mac-lan`.
        public var lanContextWindow: Int
        /// Whether the configured LAN model supports OpenAI tool calling.
        public var lanSupportsToolUse: Bool
        /// Whether the configured LAN model supports vision inputs.
        public var lanSupportsVision: Bool
        /// Optional active preset to select as `fx`'s default `provider` / `models[...]` entry.
        /// When `nil`, existing active `provider` and `models` selections are preserved verbatim.
        public var activePreset: UnkernelLLMProviderPreset?

        public init(
            proxyBaseURL: String = FxSettingsWriter.defaultProxyBaseURL,
            appleStatus: UnkernelAppleModelStatus,
            mlxStatus: UnkernelLocalMLXStatus = .unconfigured,
            cloudStatus: UnkernelCloudStatus = .unconfigured,
            lanModelName: String = "qwen3-coder:30b",
            lanContextWindow: Int = 32768,
            lanSupportsToolUse: Bool = true,
            lanSupportsVision: Bool = false,
            activePreset: UnkernelLLMProviderPreset? = nil
        ) {
            self.proxyBaseURL = proxyBaseURL
            self.appleStatus = appleStatus
            self.mlxStatus = mlxStatus
            self.cloudStatus = cloudStatus
            self.lanModelName = lanModelName
            self.lanContextWindow = lanContextWindow
            self.lanSupportsToolUse = lanSupportsToolUse
            self.lanSupportsVision = lanSupportsVision
            self.activePreset = activePreset
        }
    }

    public enum WriterError: Error, LocalizedError, Sendable, Equatable {
        case rootNotJSONObject

        public var errorDescription: String? {
            switch self {
            case .rootNotJSONObject:
                return "Existing .fx/settings.json root must be a JSON object."
            }
        }
    }

    /// Resolves `<workspaceRoot>/.fx/settings.json` (mounted at `/mnt/io/.fx/settings.json` inside Linux).
    public static func settingsFileURL(workspaceRoot: URL) -> URL {
        workspaceRoot
            .appendingPathComponent(".fx", isDirectory: true)
            .appendingPathComponent("settings.json", isDirectory: false)
    }

    /// Reads `<workspaceRoot>/.fx/settings.json` off-main if it exists.
    public static func readSettings(workspaceRoot: URL) throws -> [String: OpenAIJSONValue]? {
        MainThreadGuard.assertOffMain()
        let fileURL = settingsFileURL(workspaceRoot: workspaceRoot)
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return nil
        }
        let data = try Data(contentsOf: fileURL)
        return try parseObject(from: data)
    }

    /// Reads (if present), safely merges, and atomically writes `<workspaceRoot>/.fx/settings.json`.
    @discardableResult
    public static func writeSettings(
        workspaceRoot: URL,
        configuration: Configuration
    ) throws -> URL {
        MainThreadGuard.assertOffMain()
        let fileURL = settingsFileURL(workspaceRoot: workspaceRoot)
        let dirURL = fileURL.deletingLastPathComponent()

        let fm = FileManager.default
        if !fm.fileExists(atPath: dirURL.path) {
            try fm.createDirectory(at: dirURL, withIntermediateDirectories: true)
        }

        let existingData: Data?
        if fm.fileExists(atPath: fileURL.path) {
            existingData = try Data(contentsOf: fileURL)
        } else {
            existingData = nil
        }

        let mergedData = try mergeSettingsData(existingData, configuration: configuration)
        try mergedData.write(to: fileURL, options: [.atomic])
        return fileURL
    }

    /// Pure JSON merge function: preserves all existing top-level fields, user providers, API keys,
    /// and custom models while upserting `apple-local` and `mac-lan` provider entries.
    public static func mergeSettingsData(
        _ existingData: Data?,
        configuration: Configuration
    ) throws -> Data {
        MainThreadGuard.assertOffMain()

        var root: [String: OpenAIJSONValue]
        if let existingData, !existingData.isEmpty {
            root = try parseObject(from: existingData)
        } else {
            root = [:]
        }

        var providers = root["providers"]?.objectValue ?? [:]

        let normalizedBase = normalizedBaseURL(configuration.proxyBaseURL)
        let appleModelID = configuration.appleStatus.modelID
        let rawAppleContext = configuration.appleStatus.contextSize > 0
            ? configuration.appleStatus.contextSize
            : 4096
        // `fx` v0.0.20's built-in Turn 1 prompt + 11 tool definitions total ~6,300 tokens and `fx`
        // aborts client-side with `ContextCapacityExceeded` at 80% of `context_window` before calling
        // the proxy. Advertise at least 16,384 to `fx` so requests reach `UnkernelLLMServer`, while
        // `FoundationModelsBackend` enforces the real on-device `model.contextSize` (4,096 or 8,192).
        let appleContextWindow = max(16_384, rawAppleContext)

        let appleModelMeta: OpenAIJSONValue = .object([
            "context_window": .int(appleContextWindow),
            "supports_tool_use": .bool(configuration.appleStatus.supportsToolCalling),
            "supports_vision": .bool(configuration.appleStatus.supportsVision),
        ])

        var appleMetadataDict: [String: OpenAIJSONValue] = [
            appleModelID: appleModelMeta,
        ]
        if appleModelID != "apple-on-device" {
            appleMetadataDict["apple-on-device"] = appleModelMeta
        }

        providers[appleLocalProviderKey] = .object([
            "protocol": .string("openai-chat-completions"),
            "base_url": .string("\(normalizedBase)/apple/v1"),
            "auth": .object(["type": .string("none")]),
            "model_metadata": .object(appleMetadataDict),
        ])

        let trimmedLanModel = configuration.lanModelName.trimmingCharacters(in: .whitespacesAndNewlines)
        let lanModelKey = trimmedLanModel.isEmpty ? "qwen3-coder:30b" : trimmedLanModel

        // Preserve any extra user-defined model_metadata entries inside `mac-lan`
        var lanMetadataDict = providers[macLanProviderKey]?.objectValue?["model_metadata"]?.objectValue ?? [:]
        lanMetadataDict[lanModelKey] = .object([
            "context_window": .int(max(1024, configuration.lanContextWindow)),
            "supports_tool_use": .bool(configuration.lanSupportsToolUse),
            "supports_vision": .bool(configuration.lanSupportsVision),
        ])

        providers[macLanProviderKey] = .object([
            "protocol": .string("openai-chat-completions"),
            "base_url": .string("\(normalizedBase)/lan/v1"),
            "auth": .object(["type": .string("none")]),
            "model_metadata": .object(lanMetadataDict),
        ])

        let mlxModelKey = configuration.mlxStatus.modelID?.trimmingCharacters(in: .whitespacesAndNewlines)
            .isEmpty == false ? configuration.mlxStatus.modelID! : LocalModelCatalog.defaultDuoModelID
        let mlxContextWindow = max(16_384, configuration.mlxStatus.contextWindow)
        var mlxMetadataDict = providers[onDeviceMLXProviderKey]?.objectValue?["model_metadata"]?.objectValue ?? [:]
        mlxMetadataDict[mlxModelKey] = .object([
            "context_window": .int(mlxContextWindow),
            "supports_tool_use": .bool(configuration.mlxStatus.supportsToolCalling),
            "supports_vision": .bool(configuration.mlxStatus.supportsVision),
        ])

        providers[onDeviceMLXProviderKey] = .object([
            "protocol": .string("openai-chat-completions"),
            "base_url": .string("\(normalizedBase)/mlx/v1"),
            "auth": .object(["type": .string("none")]),
            "model_metadata": .object(mlxMetadataDict),
        ])

        let trimmedCloudModel = configuration.cloudStatus.modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        if configuration.cloudStatus.configured, !trimmedCloudModel.isEmpty {
            var cloudMetadataDict = providers[cloudProxyProviderKey]?.objectValue?["model_metadata"]?.objectValue ?? [:]
            cloudMetadataDict[trimmedCloudModel] = .object([
                "context_window": .int(max(16_384, configuration.cloudStatus.contextWindow)),
                "supports_tool_use": .bool(configuration.cloudStatus.supportsToolUse),
                "supports_vision": .bool(configuration.cloudStatus.supportsVision),
            ])
            providers[cloudProxyProviderKey] = .object([
                "protocol": .string("openai-chat-completions"),
                "base_url": .string("\(normalizedBase)/cloud/v1"),
                "auth": .object(["type": .string("none")]),
                "model_metadata": .object(cloudMetadataDict),
            ])
        }

        root["providers"] = .object(providers)

        if let preset = configuration.activePreset {
            var models = root["models"]?.objectValue ?? [:]
            switch preset {
            case .appleLocal:
                root["provider"] = .string(appleLocalProviderKey)
                models[appleLocalProviderKey] = .string(appleModelID)
                root["models"] = .object(models)

            case .onDeviceMLX:
                root["provider"] = .string(onDeviceMLXProviderKey)
                models[onDeviceMLXProviderKey] = .string(mlxModelKey)
                root["models"] = .object(models)

            case .macLan:
                root["provider"] = .string(macLanProviderKey)
                models[macLanProviderKey] = .string(lanModelKey)
                root["models"] = .object(models)

            case .cloud:
                if configuration.cloudStatus.configured, !trimmedCloudModel.isEmpty {
                    root["provider"] = .string(cloudProxyProviderKey)
                    models[cloudProxyProviderKey] = .string(trimmedCloudModel)
                    root["models"] = .object(models)
                } else {
                    // Fallback to any manual user cloud provider in .fx/settings.json without clobbering it.
                    let managedKeys: Set<String> = [
                        appleLocalProviderKey,
                        onDeviceMLXProviderKey,
                        macLanProviderKey,
                        cloudProxyProviderKey,
                    ]
                    let current = root["provider"]?.stringValue
                    if let current, managedKeys.contains(current) {
                        let cloudCandidates = providers.keys
                            .filter { !managedKeys.contains($0) }
                            .sorted()
                        if let restored = cloudCandidates.first {
                            root["provider"] = .string(restored)
                        } else {
                            root.removeValue(forKey: "provider")
                        }
                    }
                }
            }
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var encoded = try encoder.encode(OpenAIJSONValue.object(root))
        encoded.append(0x0A) // trailing newline
        return encoded
    }

    private static func parseObject(from data: Data) throws -> [String: OpenAIJSONValue] {
        let decoded = try JSONDecoder().decode(OpenAIJSONValue.self, from: data)
        guard case let .object(dict) = decoded else {
            throw WriterError.rootNotJSONObject
        }
        return dict
    }

    private static func normalizedBaseURL(_ raw: String) -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        return trimmed.isEmpty ? defaultProxyBaseURL : trimmed
    }
}

/// Alias matching design doc references to `FxSettingsManager`.
public typealias FxSettingsManager = FxSettingsWriter
