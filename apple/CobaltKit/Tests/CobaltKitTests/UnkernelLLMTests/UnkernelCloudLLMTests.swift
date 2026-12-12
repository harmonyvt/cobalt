import Foundation
import Synchronization
import Testing
@testable import CobaltKit

// MARK: - Thread-Safe Mock URLProtocol for Cloud HTTPS Proxy Tests

private final class MockCloudURLProtocol: URLProtocol, @unchecked Sendable {
    struct CapturedRequest: Sendable {
        let method: String
        let url: URL
        let headers: [String: String]
        let body: Data
    }

    struct StubResponse: Sendable {
        let statusCode: Int
        let headers: [String: String]
        let chunks: [Data]

        init(statusCode: Int = 200, contentType: String = "application/json", body: Data) {
            self.statusCode = statusCode
            self.headers = ["Content-Type": contentType]
            self.chunks = [body]
        }

        init(statusCode: Int = 200, contentType: String = "text/event-stream; charset=utf-8", chunks: [Data]) {
            self.statusCode = statusCode
            self.headers = ["Content-Type": contentType]
            self.chunks = chunks
        }
    }

    typealias Handler = @Sendable (CapturedRequest) -> StubResponse

    private static let handlers = Mutex<[String: Handler]>([:])
    private static let capturedByHost = Mutex<[String: [CapturedRequest]]>([:])

    static func register(host: String, handler: @escaping Handler) {
        handlers.withLock { $0[host] = handler }
        capturedByHost.withLock { $0[host] = [] }
    }

    static func unregister(host: String) {
        handlers.withLock { _ = $0.removeValue(forKey: host) }
        capturedByHost.withLock { _ = $0.removeValue(forKey: host) }
    }

    static func capturedRequests(forHost host: String) -> [CapturedRequest] {
        capturedByHost.withLock { $0[host] ?? [] }
    }

    static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockCloudURLProtocol.self]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host else { return false }
        return handlers.withLock { $0[host] != nil }
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url, let host = url.host else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        guard let handler = Self.handlers.withLock({ $0[host] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }

        let bodyData: Data
        if let direct = request.httpBody {
            bodyData = direct
        } else if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var collected = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let read = stream.read(&buffer, maxLength: buffer.count)
                if read > 0 {
                    collected.append(contentsOf: buffer[0..<read])
                } else {
                    break
                }
            }
            bodyData = collected
        } else {
            bodyData = Data()
        }

        let captured = CapturedRequest(
            method: request.httpMethod ?? "GET",
            url: url,
            headers: request.allHTTPHeaderFields ?? [:],
            body: bodyData
        )
        Self.capturedByHost.withLock { map in
            var list = map[host] ?? []
            list.append(captured)
            map[host] = list
        }

        let stub = handler(captured)
        guard let http = HTTPURLResponse(
            url: url,
            statusCode: stub.statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: stub.headers
        ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        for chunk in stub.chunks {
            client?.urlProtocol(self, didLoad: chunk)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

// MARK: - Cloud LLM Test Suite

@Suite("Unkernel Cloud Providers, Keychain, Proxy & Anthropic Translation Tests")
struct UnkernelCloudLLMTests {
    private static let sampleAppleStatus = UnkernelAppleModelStatus(
        available: true,
        reason: nil,
        variantName: "AFM 3 Core Advanced",
        contextSize: 8192,
        supportsToolCalling: true,
        supportsVision: true
    )

    // MARK: - 1. Keychain Isolation & Settings Persistence

    @MainActor
    @Test func settingsIsolateCloudKeysAndModelsPerProviderWithoutLeakingToDefaults() throws {
        let suiteName = "cobalt.test.unkernel.cloud.settings.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let keychain = Keychain.memory()
        let settings = Settings(defaults: defaults, keychain: keychain)

        // Default cloud provider is OpenRouter with no key stored
        #expect(settings.unkernelCloudProvider == .openrouter)
        #expect(settings.unkernelCloudModel == "anthropic/claude-sonnet-4")
        #expect(!settings.hasUnkernelCloudAPIKey(for: .openrouter))
        #expect(!settings.unkernelCloudConfiguration().statusSnapshot().configured)

        // Store distinct keys and models across multiple providers
        try settings.setUnkernelCloudAPIKey("sk-or-v1-secret-openrouter", for: .openrouter)
        settings.setUnkernelCloudModel("openai/gpt-5", for: .openrouter)

        try settings.setUnkernelCloudAPIKey("sk-ant-secret-anthropic", for: .anthropic)
        settings.setUnkernelCloudModel("claude-opus-4-20250514", for: .anthropic)

        try settings.setUnkernelCloudAPIKey("sk-openai-secret", for: .openai)
        settings.setUnkernelCloudModel("gpt-5", for: .openai)

        // Verify per-provider isolation
        #expect(settings.unkernelCloudAPIKey(for: .openrouter) == "sk-or-v1-secret-openrouter")
        #expect(settings.unkernelCloudAPIKey(for: .anthropic) == "sk-ant-secret-anthropic")
        #expect(settings.unkernelCloudAPIKey(for: .openai) == "sk-openai-secret")
        #expect(settings.unkernelCloudAPIKey(for: .gemini) == nil)

        // Switching providers remembers both model & key
        settings.unkernelCloudProvider = .anthropic
        #expect(settings.unkernelCloudModel == "claude-opus-4-20250514")
        #expect(settings.unkernelCloudConfiguration().apiKey == "sk-ant-secret-anthropic")
        #expect(settings.unkernelCloudConfiguration().statusSnapshot().configured)

        settings.unkernelCloudProvider = .openrouter
        #expect(settings.unkernelCloudModel == "openai/gpt-5")
        #expect(settings.unkernelCloudConfiguration().apiKey == "sk-or-v1-secret-openrouter")

        // Clearing one key never touches other providers
        settings.clearUnkernelCloudAPIKey(for: .openrouter)
        #expect(!settings.hasUnkernelCloudAPIKey(for: .openrouter))
        #expect(settings.hasUnkernelCloudAPIKey(for: .anthropic))
        #expect(settings.unkernelCloudAPIKey(for: .anthropic) == "sk-ant-secret-anthropic")

        // Ensure NO secret was ever persisted into UserDefaults
        let allDefaultsDump = String(describing: defaults.dictionaryRepresentation())
        #expect(!allDefaultsDump.contains("sk-or-v1-secret-openrouter"))
        #expect(!allDefaultsDump.contains("sk-ant-secret-anthropic"))
        #expect(!allDefaultsDump.contains("sk-openai-secret"))

        // Custom provider requires HTTPS URL + model ID, but API key is optional
        settings.unkernelCloudProvider = .custom
        settings.unkernelCloudCustomURL = "http://insecure.example.com/v1"
        settings.unkernelCloudModel = "my-custom-model"
        #expect(!settings.unkernelCloudConfiguration().statusSnapshot().configured)

        settings.unkernelCloudCustomURL = "https://gateway.example.com/v1"
        let customStatus = settings.unkernelCloudConfiguration().statusSnapshot()
        #expect(customStatus.configured)
        #expect(customStatus.baseURL?.absoluteString == "https://gateway.example.com/v1")
        #expect(!customStatus.hasAPIKey)
    }

    // MARK: - 2. FxSettingsWriter Cloud Proxy Merge & Secret Isolation

    @Test func fxSettingsWriterWritesCloudProxyWithoutAPIKeyAndPreservesManualProviders() throws {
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
                "api_key": "sk-ant-manual-keep-me"
              }
            }
          }
        }
        """

        let cloudConfig = UnkernelCloudConfiguration(
            provider: .openrouter,
            modelID: "anthropic/claude-sonnet-4",
            apiKey: "sk-or-v1-MUST-NEVER-APPEAR-IN-FX-JSON"
        )
        let merged = try FxSettingsWriter.mergeSettingsData(
            Data(existingJSON.utf8),
            configuration: FxSettingsWriter.Configuration(
                appleStatus: Self.sampleAppleStatus,
                cloudStatus: cloudConfig.statusSnapshot(),
                activePreset: .cloud
            )
        )

        let rawText = try #require(String(data: merged, encoding: .utf8))
        #expect(!rawText.contains("sk-or-v1-MUST-NEVER-APPEAR-IN-FX-JSON"))
        #expect(rawText.contains("sk-ant-manual-keep-me"))

        let root = try JSONDecoder().decode(OpenAIJSONValue.self, from: merged).objectValue
        #expect(root?["provider"]?.stringValue == "cloud-proxy")
        #expect(root?["theme"]?.stringValue == "tokyo-night")
        #expect(root?["models"]?.objectValue?["cloud-proxy"]?.stringValue == "anthropic/claude-sonnet-4")
        #expect(root?["models"]?.objectValue?["anthropic"]?.stringValue == "claude-sonnet-4-6")

        let providers = try #require(root?["providers"]?.objectValue)
        let cloudProxy = try #require(providers["cloud-proxy"]?.objectValue)
        #expect(cloudProxy["protocol"]?.stringValue == "openai-chat-completions")
        #expect(cloudProxy["base_url"]?.stringValue == "http://127.0.0.1:11435/cloud/v1")
        #expect(cloudProxy["auth"]?.objectValue?["type"]?.stringValue == "none")

        let meta = try #require(cloudProxy["model_metadata"]?.objectValue?["anthropic/claude-sonnet-4"]?.objectValue)
        #expect(meta["context_window"]?.intValue == 200_000)
        #expect(meta["supports_tool_use"]?.boolValue == true)
        #expect(meta["supports_vision"]?.boolValue == true)
    }

    // MARK: - 3. OpenAI-Compatible Cloud Proxy Forwarding & HTTPS Enforcement

    @Test func cloudProxyForwardsOpenRouterStreamingAndInjectsKeychainHeaderOverGuestAuth() async throws {
        let host = "openrouter-\(UUID().uuidString.lowercased()).test"
        defer { MockCloudURLProtocol.unregister(host: host) }

        let sseChunks = [
            Data("data: {\"id\":\"or-1\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"Hello \"}}]}\n\n".utf8),
            Data("data: {\"id\":\"or-1\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"from OpenRouter!\"}}]}\n\n".utf8),
            Data("data: [DONE]\n\n".utf8),
        ]
        let modelsJSON = Data("""
        {
          "data": [
            {
              "id": "anthropic/claude-sonnet-4",
              "name": "Anthropic: Claude Sonnet 4",
              "context_length": 200000,
              "supported_parameters": ["tools", "tool_choice"],
              "architecture": {"input_modalities": ["text", "image"]}
            },
            {
              "id": "deepseek/deepseek-r1",
              "name": "DeepSeek R1",
              "context_length": 128000,
              "supported_parameters": ["tools"],
              "architecture": {"input_modalities": ["text"]}
            }
          ]
        }
        """.utf8)

        MockCloudURLProtocol.register(host: host) { req in
            if req.url.path.hasSuffix("/models") {
                return .init(statusCode: 200, contentType: "application/json", body: modelsJSON)
            }
            return .init(statusCode: 200, contentType: "text/event-stream; charset=utf-8", chunks: sseChunks)
        }

        let server = UnkernelLLMServer(
            appleBackend: UnavailableAppleModelBackend(reason: "Test"),
            urlSession: MockCloudURLProtocol.makeSession()
        )
        let port = try await server.start()
        defer { Task { await server.stop() } }

        // Before configuring cloud, /cloud/v1/chat/completions returns 503 cloud_unconfigured
        var unconfReq = URLRequest(url: try #require(URL(string: "http://127.0.0.1:\(port)/cloud/v1/chat/completions")))
        unconfReq.httpMethod = "POST"
        unconfReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        unconfReq.httpBody = Data("{\"model\":\"anthropic/claude-sonnet-4\",\"messages\":[]}".utf8)
        let (unconfData, unconfResp) = try await URLSession.shared.data(for: unconfReq)
        #expect((unconfResp as? HTTPURLResponse)?.statusCode == 503)
        let unconfErr = try JSONDecoder().decode(OpenAIErrorEnvelope.self, from: unconfData)
        #expect(unconfErr.error.code == "cloud_unconfigured")

        // Configure OpenRouter with mock HTTPS base URL
        let cloudConfig = UnkernelCloudConfiguration(
            provider: .openrouter,
            baseURL: URL(string: "https://\(host)/api/v1"),
            modelID: "anthropic/claude-sonnet-4",
            apiKey: "sk-or-v1-host-keychain-secret"
        )
        await server.configureCloud(cloudConfig)

        // 1. Streaming /cloud/v1/chat/completions with a decoy guest Authorization header
        var chatReq = URLRequest(url: try #require(URL(string: "http://127.0.0.1:\(port)/cloud/v1/chat/completions")))
        chatReq.httpMethod = "POST"
        chatReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        chatReq.setValue("Bearer guest-should-be-ignored", forHTTPHeaderField: "Authorization")
        chatReq.httpBody = Data("{\"model\":\"anthropic/claude-sonnet-4\",\"stream\":true,\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}".utf8)

        let (chatData, chatResp) = try await URLSession.shared.data(for: chatReq)
        let chatHTTP = try #require(chatResp as? HTTPURLResponse)
        #expect(chatHTTP.statusCode == 200)
        #expect(chatHTTP.value(forHTTPHeaderField: "Content-Type")?.contains("text/event-stream") == true)

        let sseText = try #require(String(data: chatData, encoding: .utf8))
        #expect(sseText.contains("Hello "))
        #expect(sseText.contains("from OpenRouter!"))
        #expect(sseText.contains("data: [DONE]"))

        // 2. fetchCloudModels parses context_length, tool support, and vision modality
        let liveModels = try await server.fetchCloudModels()
        #expect(liveModels.count == 2)
        #expect(liveModels[0].id == "anthropic/claude-sonnet-4")
        #expect(liveModels[0].contextWindow == 200_000)
        #expect(liveModels[0].supportsToolUse == true)
        #expect(liveModels[0].supportsVision == true)
        #expect(liveModels[1].id == "deepseek/deepseek-r1")
        #expect(liveModels[1].supportsVision == false)

        // 3. testCloudConnection reports success + model count
        let testResult = await server.testCloudConnection()
        #expect(testResult.ok)
        #expect(testResult.modelCount == 2)

        // Verify upstream received host Keychain Authorization + OpenRouter headers (NOT guest auth)
        let captured = MockCloudURLProtocol.capturedRequests(forHost: host)
        #expect(captured.count == 3)
        #expect(captured[0].url.path == "/api/v1/chat/completions")
        #expect(captured[0].headers["Authorization"] == "Bearer sk-or-v1-host-keychain-secret")
        #expect(captured[0].headers["X-Title"] == "Cobalt")
        #expect(captured[0].headers["HTTP-Referer"] == "https://capybaraharmony.com")
    }

    @Test func cloudConnectionTestRejectsNonHTTPSAndReportsHTTP401Cleanly() async throws {
        let host = "openai-auth-\(UUID().uuidString.lowercased()).test"
        defer { MockCloudURLProtocol.unregister(host: host) }

        MockCloudURLProtocol.register(host: host) { _ in
            .init(
                statusCode: 401,
                contentType: "application/json",
                body: Data("{\"error\":{\"message\":\"Incorrect API key provided\",\"type\":\"invalid_request_error\"}}".utf8)
            )
        }

        let server = UnkernelLLMServer(
            appleBackend: UnavailableAppleModelBackend(reason: "Test"),
            urlSession: MockCloudURLProtocol.makeSession()
        )

        // HTTP URL rejected before network
        let insecure = UnkernelCloudConfiguration(
            provider: .custom,
            baseURL: URL(string: "http://\(host)/v1"),
            modelID: "gpt-5"
        )
        let insecureResult = await server.testCloudConnection(configuration: insecure)
        #expect(!insecureResult.ok)
        #expect(insecureResult.message.lowercased().contains("https://"))

        // 401 reported cleanly without leaking key
        let badKey = UnkernelCloudConfiguration(
            provider: .openai,
            baseURL: URL(string: "https://\(host)/v1"),
            modelID: "gpt-5",
            apiKey: "sk-bad-secret-value"
        )
        let authResult = await server.testCloudConnection(configuration: badKey)
        #expect(!authResult.ok)
        #expect(authResult.message.contains("401"))
        #expect(!authResult.message.contains("sk-bad-secret-value"))
    }

    // MARK: - 4. Anthropic Messages Request, Non-Streaming & Streaming SSE Translation

    @Test func anthropicAdapterTranslatesSystemToolsMergedToolResultsAndVision() throws {
        let req = OpenAIChatCompletionRequest(
            model: "claude-sonnet-4-20250514",
            messages: [
                .system("You are fx inside Linux."),
                OpenAIMessage(
                    role: "user",
                    content: .parts([
                        OpenAIMessageContentPart(type: "text", text: "Inspect this frame"),
                        OpenAIMessageContentPart(
                            type: "image_url",
                            imageUrl: OpenAIImageURL(url: "data:image/png;base64,iVBORw0KGgo=")
                        ),
                    ])
                ),
                .assistant(
                    "Checking files.",
                    toolCalls: [
                        OpenAIToolCall(
                            id: "call_1",
                            function: OpenAIFunctionCall(name: "shell", arguments: "{\"cmd\":\"ls\"}")
                        ),
                        OpenAIToolCall(
                            id: "call_2",
                            function: OpenAIFunctionCall(name: "read", arguments: "{\"path\":\"/mnt/io/a.txt\"}")
                        ),
                    ]
                ),
                .tool(callId: "call_1", name: "shell", content: "a.txt\n"),
                .tool(callId: "call_2", name: "read", content: "hello world"),
            ],
            tools: [
                OpenAITool(
                    function: OpenAIFunctionDefinition(
                        name: "shell",
                        description: "Run bash command",
                        parameters: [
                            "type": .string("object"),
                            "properties": .object(["cmd": .object(["type": .string("string")])]),
                        ]
                    )
                ),
            ],
            toolChoice: .required,
            stream: true,
            temperature: 0.2,
            maxCompletionTokens: 4096,
            stop: .single("END")
        )

        let bodyData = try AnthropicMessagesAdapter.translateRequest(req)
        let root = try #require(try JSONDecoder().decode(OpenAIJSONValue.self, from: bodyData).objectValue)

        #expect(root["model"]?.stringValue == "claude-sonnet-4-20250514")
        #expect(root["system"]?.stringValue == "You are fx inside Linux.")
        #expect(root["max_tokens"]?.intValue == 4096)
        #expect(root["stream"]?.boolValue == true)
        #expect(root["stop_sequences"]?.arrayValue == [.string("END")])
        #expect(root["tool_choice"]?.objectValue?["type"]?.stringValue == "any")

        let messages = try #require(root["messages"]?.arrayValue)
        // Consecutive tool messages must be merged into a single user message!
        #expect(messages.count == 3)
        #expect(messages[0].objectValue?["role"]?.stringValue == "user")
        #expect(messages[1].objectValue?["role"]?.stringValue == "assistant")
        #expect(messages[2].objectValue?["role"]?.stringValue == "user")

        // Verify user vision block
        let userBlocks = try #require(messages[0].objectValue?["content"]?.arrayValue)
        #expect(userBlocks.count == 2)
        #expect(userBlocks[1].objectValue?["type"]?.stringValue == "image")
        #expect(userBlocks[1].objectValue?["source"]?.objectValue?["media_type"]?.stringValue == "image/png")

        // Verify assistant has text + 2 tool_use blocks
        let assistantBlocks = try #require(messages[1].objectValue?["content"]?.arrayValue)
        #expect(assistantBlocks.count == 3)
        #expect(assistantBlocks[1].objectValue?["type"]?.stringValue == "tool_use")
        #expect(assistantBlocks[1].objectValue?["id"]?.stringValue == "call_1")
        #expect(assistantBlocks[1].objectValue?["input"]?.objectValue?["cmd"]?.stringValue == "ls")

        // Verify merged user message has 2 tool_result blocks
        let toolResultBlocks = try #require(messages[2].objectValue?["content"]?.arrayValue)
        #expect(toolResultBlocks.count == 2)
        #expect(toolResultBlocks[0].objectValue?["type"]?.stringValue == "tool_result")
        #expect(toolResultBlocks[0].objectValue?["tool_use_id"]?.stringValue == "call_1")
        #expect(toolResultBlocks[1].objectValue?["tool_use_id"]?.stringValue == "call_2")
    }

    @Test func anthropicProxyTranslatesStreamingSSEAndToolCallsEndToEnd() async throws {
        let host = "anthropic-\(UUID().uuidString.lowercased()).test"
        defer { MockCloudURLProtocol.unregister(host: host) }

        let anthropicSSE: [Data] = [
            Data("event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_01abc\",\"model\":\"claude-sonnet-4-20250514\",\"usage\":{\"input_tokens\":55}}}\n\n".utf8),
            Data("event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n".utf8),
            Data("event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"Checking disk.\"}}\n\n".utf8),
            Data("event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":0}\n\n".utf8),
            Data("event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_01\",\"name\":\"shell\",\"input\":{}}}\n\n".utf8),
            Data("event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"cmd\\\":\"}}\n\n".utf8),
            Data("event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"\\\"df -h\\\"}\"}}\n\n".utf8),
            Data("event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":1}\n\n".utf8),
            Data("event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":24}}\n\n".utf8),
            Data("event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n".utf8),
        ]

        let anthropicNonStreamJSON = Data("""
        {
          "id": "msg_02xyz",
          "type": "message",
          "role": "assistant",
          "model": "claude-sonnet-4-20250514",
          "content": [
            {"type": "text", "text": "Done."},
            {"type": "tool_use", "id": "toolu_02", "name": "read", "input": {"path": "README.md"}}
          ],
          "stop_reason": "tool_use",
          "usage": {"input_tokens": 100, "output_tokens": 30}
        }
        """.utf8)

        let anthropicModelsJSON = Data("""
        {
          "data": [
            {"id": "claude-sonnet-4-20250514", "display_name": "Claude Sonnet 4"}
          ]
        }
        """.utf8)

        MockCloudURLProtocol.register(host: host) { req in
            if req.url.path.hasSuffix("/models") {
                return .init(statusCode: 200, contentType: "application/json", body: anthropicModelsJSON)
            }
            let bodyObj = try? JSONDecoder().decode(OpenAIJSONValue.self, from: req.body).objectValue
            let isStream = bodyObj?["stream"]?.boolValue == true
            if isStream {
                return .init(statusCode: 200, contentType: "text/event-stream", chunks: anthropicSSE)
            }
            return .init(statusCode: 200, contentType: "application/json", body: anthropicNonStreamJSON)
        }

        let server = UnkernelLLMServer(
            appleBackend: UnavailableAppleModelBackend(reason: "Test"),
            urlSession: MockCloudURLProtocol.makeSession()
        )
        let port = try await server.start()
        defer { Task { await server.stop() } }

        await server.configureCloud(
            UnkernelCloudConfiguration(
                provider: .anthropic,
                baseURL: URL(string: "https://\(host)/v1"),
                modelID: "claude-sonnet-4-20250514",
                apiKey: "sk-ant-keychain-only"
            )
        )

        // 1. Streaming SSE translation
        var streamReq = URLRequest(url: try #require(URL(string: "http://127.0.0.1:\(port)/cloud/v1/chat/completions")))
        streamReq.httpMethod = "POST"
        streamReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        streamReq.httpBody = try JSONEncoder().encode(
            OpenAIChatCompletionRequest(
                model: "claude-sonnet-4-20250514",
                messages: [.user("Check disk space")],
                stream: true
            )
        )

        let (streamData, streamResp) = try await URLSession.shared.data(for: streamReq)
        let streamHTTP = try #require(streamResp as? HTTPURLResponse)
        #expect(streamHTTP.statusCode == 200)
        #expect(streamHTTP.value(forHTTPHeaderField: "Content-Type")?.contains("text/event-stream") == true)

        let rawSSE = try #require(String(data: streamData, encoding: .utf8))
        let dataLines = rawSSE
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.hasPrefix("data: ") }
        #expect(dataLines.last == "data: [DONE]")

        let chunks = try dataLines.dropLast().map { line in
            try JSONDecoder().decode(
                OpenAIChatCompletionChunk.self,
                from: Data(String(line.dropFirst("data: ".count)).utf8)
            )
        }

        let text = chunks.compactMap { $0.choices.first?.delta.content }.joined()
        #expect(text == "Checking disk.")

        let toolDeltas = chunks.flatMap { $0.choices.first?.delta.toolCalls ?? [] }
        #expect(toolDeltas.count == 3)
        // Block index 1 in Anthropic must map to OpenAI tool_calls index 0!
        #expect(toolDeltas.allSatisfy { $0.index == 0 })
        #expect(toolDeltas[0].id == "toolu_01")
        #expect(toolDeltas[0].function.name == "shell")
        #expect(toolDeltas.map(\.function.arguments).joined() == "{\"cmd\":\"df -h\"}")

        let finalChunk = try #require(chunks.last)
        #expect(finalChunk.choices.first?.finishReason == "tool_calls")
        #expect(finalChunk.usage == OpenAIUsage(promptTokens: 55, completionTokens: 24, totalTokens: 79))

        // 2. Non-streaming JSON translation
        var jsonReq = URLRequest(url: try #require(URL(string: "http://127.0.0.1:\(port)/cloud/v1/chat/completions")))
        jsonReq.httpMethod = "POST"
        jsonReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        jsonReq.httpBody = try JSONEncoder().encode(
            OpenAIChatCompletionRequest(
                model: "claude-sonnet-4-20250514",
                messages: [.user("Read README")],
                stream: false
            )
        )
        let (jsonData, jsonResp) = try await URLSession.shared.data(for: jsonReq)
        #expect((jsonResp as? HTTPURLResponse)?.statusCode == 200)
        let decodedResp = try JSONDecoder().decode(OpenAIChatCompletionResponse.self, from: jsonData)
        #expect(decodedResp.id == "msg_02xyz")
        #expect(decodedResp.choices.first?.finishReason == "tool_calls")
        #expect(decodedResp.choices.first?.message.content == "Done.")
        #expect(decodedResp.choices.first?.message.toolCalls?.first?.id == "toolu_02")
        #expect(decodedResp.choices.first?.message.toolCalls?.first?.function.arguments == "{\"path\":\"README.md\"}")
        #expect(decodedResp.usage == OpenAIUsage(promptTokens: 100, completionTokens: 30, totalTokens: 130))

        // 3. /cloud/v1/models translation
        let (modelsData, modelsResp) = try await URLSession.shared.data(
            from: try #require(URL(string: "http://127.0.0.1:\(port)/cloud/v1/models"))
        )
        #expect((modelsResp as? HTTPURLResponse)?.statusCode == 200)
        let modelsList = try JSONDecoder().decode(OpenAIModelListResponse.self, from: modelsData)
        #expect(modelsList.data.first?.id == "claude-sonnet-4-20250514")
        #expect(modelsList.data.first?.ownedBy == "anthropic")

        // Verify Anthropic headers were sent to /v1/messages
        let captured = MockCloudURLProtocol.capturedRequests(forHost: host)
        #expect(captured.count == 3)
        #expect(captured[0].url.path == "/v1/messages")
        #expect(captured[0].headers["x-api-key"] == "sk-ant-keychain-only")
        #expect(captured[0].headers["anthropic-version"] == AnthropicMessagesAdapter.apiVersion)
        #expect(captured[0].headers["Authorization"] == nil)
    }

    // MARK: - 5. Status Formatting

    @Test func statusFormatterRendersCompactCloudBadgesAndReadiness() {
        let unconfiguredStatus = UnkernelLLMServerStatus(
            running: true,
            port: 12345,
            appleStatus: Self.sampleAppleStatus,
            cloudStatus: .unconfigured,
            lanBaseURL: nil,
            lanModelName: "qwen3-coder:30b",
            requestsServed: 0,
            lastError: nil
        )
        #expect(TerminalLLMStatusFormatter.shortBadge(preset: .cloud, status: unconfiguredStatus) == "cloud · setup")
        #expect(!TerminalLLMStatusFormatter.isReady(preset: .cloud, status: unconfiguredStatus))

        let openRouterStatus = UnkernelLLMServerStatus(
            running: true,
            port: 12345,
            appleStatus: Self.sampleAppleStatus,
            cloudStatus: UnkernelCloudConfiguration(
                provider: .openrouter,
                modelID: "anthropic/claude-sonnet-4",
                apiKey: "sk-or-test"
            ).statusSnapshot(),
            lanBaseURL: nil,
            lanModelName: "qwen3-coder:30b",
            requestsServed: 0,
            lastError: nil
        )
        #expect(TerminalLLMStatusFormatter.shortBadge(preset: .cloud, status: openRouterStatus) == "openrouter · claude-sonnet-4")
        #expect(TerminalLLMStatusFormatter.isReady(preset: .cloud, status: openRouterStatus))

        let anthropicStatus = UnkernelLLMServerStatus(
            running: true,
            port: 12345,
            appleStatus: Self.sampleAppleStatus,
            cloudStatus: UnkernelCloudConfiguration(
                provider: .anthropic,
                modelID: "claude-sonnet-4-20250514",
                apiKey: "sk-ant-test"
            ).statusSnapshot(),
            lanBaseURL: nil,
            lanModelName: "qwen3-coder:30b",
            requestsServed: 0,
            lastError: nil
        )
        #expect(TerminalLLMStatusFormatter.shortBadge(preset: .cloud, status: anthropicStatus) == "anthropic · claude-sonnet-4")
        #expect(TerminalLLMStatusFormatter.detailedLabel(preset: .cloud, status: anthropicStatus).contains("200k"))

        let openAIStatus = UnkernelLLMServerStatus(
            running: true,
            port: 12345,
            appleStatus: Self.sampleAppleStatus,
            cloudStatus: UnkernelCloudConfiguration(
                provider: .openai,
                modelID: "gpt-5",
                apiKey: "sk-test"
            ).statusSnapshot(),
            lanBaseURL: nil,
            lanModelName: "qwen3-coder:30b",
            requestsServed: 0,
            lastError: nil
        )
        #expect(TerminalLLMStatusFormatter.shortBadge(preset: .cloud, status: openAIStatus) == "openai · gpt-5")

        // When server is stopped, isReady is false even if configured
        let stoppedCloudStatus = UnkernelLLMServerStatus(
            running: false,
            port: 0,
            appleStatus: Self.sampleAppleStatus,
            cloudStatus: openAIStatus.cloudStatus,
            lanBaseURL: nil,
            lanModelName: "qwen3-coder:30b",
            requestsServed: 0,
            lastError: nil
        )
        #expect(!TerminalLLMStatusFormatter.isReady(preset: .cloud, status: stoppedCloudStatus))
    }

    // MARK: - 6. UnkernelStore End-to-End Cloud Wiring

    @Test func applyLLMSettingsStartsServerAndWritesCloudProxyWhenCloudConfigured() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("unkernel-cloud-wiring-\(UUID().uuidString)", isDirectory: true)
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

        await store.applyLLMSettings(
            preset: .cloud,
            cloudConfig: UnkernelCloudConfiguration(
                provider: .gemini,
                modelID: "gemini-2.5-pro",
                apiKey: "AIza-test-secret-never-on-disk"
            )
        )

        let status = await MainActor.run { store.llmStatus }
        #expect(status.running)
        #expect(status.port > 0)
        #expect(status.cloudStatus.configured)
        #expect(status.cloudStatus.provider == .gemini)
        #expect(status.cloudStatus.modelID == "gemini-2.5-pro")
        #expect(await engine.currentLLMProxyPort() == status.port)

        let fxFile = FxSettingsWriter.settingsFileURL(workspaceRoot: ioDir)
        let raw = try String(contentsOf: fxFile, encoding: .utf8)
        #expect(!raw.contains("AIza-test-secret-never-on-disk"))

        let parsed = try #require(try await Task.detached {
            try FxSettingsWriter.readSettings(workspaceRoot: ioDir)
        }.value)
        #expect(parsed["provider"]?.stringValue == "cloud-proxy")
        #expect(parsed["models"]?.objectValue?["cloud-proxy"]?.stringValue == "gemini-2.5-pro")
        #expect(parsed["providers"]?.objectValue?["cloud-proxy"]?.objectValue?["base_url"]?.stringValue == "http://127.0.0.1:11435/cloud/v1")
    }

    // MARK: - 7. Unified Chat Hub 2-Axis Identity Formatting

    @Test func cloudChatInfoAndBrainKindFormatDistinctIdentityLabels() {
        let haikuGateway = CloudChatInfo(provider: "cloudflare-ai-gateway", model: "claude-haiku-5-5", gateway: true)
        #expect(haikuGateway.shortModelLabel == "haiku 5.5")
        #expect(haikuGateway.providerLabel == "cloudflare ai gateway")

        let sonnetDirect = CloudChatInfo(provider: "anthropic", model: "claude-sonnet-4-20250514", gateway: false)
        #expect(sonnetDirect.shortModelLabel == "sonnet 4")
        #expect(sonnetDirect.providerLabel == "anthropic")

        #expect(TerminalLLMStatusFormatter.brainKind(for: .appleLocal) == .onDevice)
        #expect(TerminalLLMStatusFormatter.brainKind(for: .onDeviceMLX) == .onDevice)
        #expect(TerminalLLMStatusFormatter.brainKind(for: .macLan) == .macLan)
        #expect(TerminalLLMStatusFormatter.brainKind(for: .cloud) == .byokCloud)

        let unconfiguredCloud = UnkernelLLMServerStatus.stopped
        #expect(TerminalLLMStatusFormatter.toolbarBadge(preset: .cloud, status: unconfiguredCloud) == "byok · setup")
    }
}
