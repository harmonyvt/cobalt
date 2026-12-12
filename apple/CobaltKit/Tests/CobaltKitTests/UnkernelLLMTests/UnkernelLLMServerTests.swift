import Foundation
import Network
import Testing
@testable import CobaltKit

@Suite("UnkernelLLMServer End-to-End HTTP & Streaming Tests")
struct UnkernelLLMServerTests {
    // MARK: - Mock Apple Backend

    private actor MockAppleBackend: UnkernelAppleModelBackend {
        private var currentStatus: UnkernelAppleModelStatus
        private var script: [OpenAIStreamEvent]
        private var scriptedError: Error?
        private(set) var lastRequest: OpenAIChatCompletionRequest?
        private(set) var resetSessionCount = 0

        init(
            status: UnkernelAppleModelStatus = UnkernelAppleModelStatus(
                available: true,
                reason: nil,
                variantName: "AFM 3 Core Advanced",
                contextSize: 8192,
                supportsToolCalling: true,
                supportsVision: true
            ),
            script: [OpenAIStreamEvent] = [],
            error: Error? = nil
        ) {
            self.currentStatus = status
            self.script = script
            self.scriptedError = error
        }

        func setScript(_ events: [OpenAIStreamEvent], error: Error? = nil) {
            self.script = events
            self.scriptedError = error
        }

        func status() async -> UnkernelAppleModelStatus {
            currentStatus
        }

        func resetSession() async {
            resetSessionCount += 1
        }

        nonisolated func streamCompletion(_ request: OpenAIChatCompletionRequest) -> AsyncThrowingStream<OpenAIStreamEvent, Error> {
            AsyncThrowingStream { continuation in
                Task {
                    let (events, err) = await self.recordAndLoad(request)
                    if let err {
                        continuation.finish(throwing: err)
                        return
                    }
                    for event in events {
                        continuation.yield(event)
                    }
                    continuation.finish()
                }
            }
        }

        private func recordAndLoad(_ request: OpenAIChatCompletionRequest) -> ([OpenAIStreamEvent], Error?) {
            lastRequest = request
            return (script, scriptedError)
        }
    }

    // MARK: - Tiny Mock Upstream LAN Server

    private actor MockLANUpstreamServer {
        struct CapturedRequest: Sendable {
            let method: String
            let path: String
            let authorization: String?
            let body: Data
        }

        private let queue = DispatchQueue(label: "com.capybaraharmony.cobalt.test.mock-lan", qos: .userInitiated)
        private var listener: NWListener?
        private var port: UInt16 = 0
        private var sseChunks: [String]
        private var jsonBody: Data
        private(set) var capturedRequests: [CapturedRequest] = []

        init(sseChunks: [String], jsonBody: Data = Data("{\"object\":\"list\",\"data\":[{\"id\":\"qwen3-coder:30b\"}]}".utf8)) {
            self.sseChunks = sseChunks
            self.jsonBody = jsonBody
        }

        func start() async throws -> UInt16 {
            let tcp = NWProtocolTCP.Options()
            tcp.noDelay = true
            let params = NWParameters(tls: nil, tcp: tcp)
            params.allowLocalEndpointReuse = true
            params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)

            let nwListener = try NWListener(using: params)
            self.listener = nwListener

            let boundPort: UInt16 = try await withCheckedThrowingContinuation { cont in
                final class Gate: @unchecked Sendable {
                    let lock = NSLock()
                    var c: CheckedContinuation<UInt16, Error>?
                    init(_ c: CheckedContinuation<UInt16, Error>) { self.c = c }
                    func ok(_ p: UInt16) {
                        lock.lock(); let x = c; c = nil; lock.unlock()
                        x?.resume(returning: p)
                    }
                    func fail(_ e: Error) {
                        lock.lock(); let x = c; c = nil; lock.unlock()
                        x?.resume(throwing: e)
                    }
                }
                let gate = Gate(cont)
                nwListener.stateUpdateHandler = { state in
                    if case .ready = state, let p = nwListener.port?.rawValue, p > 0 {
                        gate.ok(p)
                    } else if case let .failed(err) = state {
                        gate.fail(err)
                    }
                }
                nwListener.newConnectionHandler = { [weak self] conn in
                    Task { await self?.handle(conn) }
                }
                nwListener.start(queue: queue)
            }
            self.port = boundPort
            return boundPort
        }

        func stop() {
            listener?.cancel()
            listener = nil
        }

        private func handle(_ conn: NWConnection) {
            let chunksCopy = sseChunks
            let jsonCopy = jsonBody
            conn.start(queue: queue)
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, _, _ in
                guard let data, let text = String(data: data, encoding: .utf8) else {
                    conn.cancel()
                    return
                }
                let parts = text.components(separatedBy: "\r\n\r\n")
                let headLines = (parts.first ?? "").components(separatedBy: "\r\n")
                let reqTokens = (headLines.first ?? "").split(separator: " ")
                let method = reqTokens.count > 0 ? String(reqTokens[0]) : "GET"
                let path = reqTokens.count > 1 ? String(reqTokens[1]) : "/"
                var auth: String?
                for line in headLines.dropFirst() {
                    if line.lowercased().hasPrefix("authorization:") {
                        auth = line.dropFirst("authorization:".count).trimmingCharacters(in: .whitespaces)
                    }
                }
                let bodyStr = parts.count > 1 ? parts.dropFirst().joined(separator: "\r\n\r\n") : ""
                let captured = CapturedRequest(method: method, path: path, authorization: auth, body: Data(bodyStr.utf8))
                Task { await self?.record(captured) }

                if path.hasSuffix("/models") {
                    let resp = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(jsonCopy.count)\r\nConnection: close\r\n\r\n"
                    var out = Data(resp.utf8)
                    out.append(jsonCopy)
                    conn.send(content: out, completion: .contentProcessed { _ in conn.cancel() })
                    return
                }

                // Stream SSE chunks sequentially with small delays to exercise true streaming pass-through
                let head = Data("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream; charset=utf-8\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n".utf8)
                conn.send(content: head, completion: .contentProcessed { _ in
                    Self.sendNextChunk(conn: conn, chunks: chunksCopy, index: 0)
                })
            }
        }

        private static func sendNextChunk(conn: NWConnection, chunks: [String], index: Int) {
            if index >= chunks.count {
                conn.send(content: Data("0\r\n\r\n".utf8), completion: .contentProcessed { _ in
                    conn.cancel()
                })
                return
            }
            let payload = Data(chunks[index].utf8)
            var frame = Data("\(String(payload.count, radix: 16))\r\n".utf8)
            frame.append(payload)
            frame.append(Data("\r\n".utf8))
            conn.send(content: frame, completion: .contentProcessed { _ in
                Self.sendNextChunk(conn: conn, chunks: chunks, index: index + 1)
            })
        }

        private func record(_ req: CapturedRequest) {
            capturedRequests.append(req)
        }
    }

    // MARK: - Tests

    @Test func appleModelsEndpointReturnsRealContextWindowAndCapabilities() async throws {
        let backend = MockAppleBackend()
        let server = UnkernelLLMServer(appleBackend: backend)
        let port = try await server.start()
        defer { Task { await server.stop() } }

        let url = try #require(URL(string: "http://127.0.0.1:\(port)/apple/v1/models"))
        let (data, response) = try await URLSession.shared.data(from: url)
        let http = try #require(response as? HTTPURLResponse)
        #expect(http.statusCode == 200)

        let decoded = try JSONDecoder().decode(OpenAIModelListResponse.self, from: data)
        #expect(decoded.object == "list")
        #expect(decoded.data.contains { $0.id == "apple-on-device-advanced" && $0.contextWindow == 8192 })
        #expect(decoded.data.contains { $0.id == "apple-on-device" && $0.supportsToolUse == true && $0.supportsVision == true })
    }

    @Test func appleChatCompletionsStreamingSSEEmitsContentToolCallsUsageAndDone() async throws {
        let backend = MockAppleBackend(script: [
            .contentDelta("Let me check that file. "),
            .toolCallDelta(index: 0, id: "call_0", name: "read", argumentsDelta: "{\"path\":"),
            .toolCallDelta(index: 0, id: nil, name: nil, argumentsDelta: "\"Package.swift\"}"),
            .usage(OpenAIUsage(promptTokens: 42, completionTokens: 18, totalTokens: 60)),
            .finish(reason: "tool_calls"),
        ])

        let server = UnkernelLLMServer(appleBackend: backend)
        let port = try await server.start()
        defer { Task { await server.stop() } }

        var req = URLRequest(url: try #require(URL(string: "http://127.0.0.1:\(port)/apple/v1/chat/completions")))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let payload = OpenAIChatCompletionRequest(
            model: "apple-on-device-advanced",
            messages: [.user("Read Package.swift")],
            stream: true
        )
        req.httpBody = try JSONEncoder().encode(payload)

        let (data, response) = try await URLSession.shared.data(for: req)
        let http = try #require(response as? HTTPURLResponse)
        #expect(http.statusCode == 200)
        #expect(http.value(forHTTPHeaderField: "Content-Type")?.contains("text/event-stream") == true)

        let rawSSE = try #require(String(data: data, encoding: .utf8))
        let lines = rawSSE
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.hasPrefix("data: ") }

        #expect(lines.last == "data: [DONE]")

        let jsonPayloads = lines.dropLast().map { String($0.dropFirst("data: ".count)) }
        let chunks = try jsonPayloads.map { line in
            try JSONDecoder().decode(OpenAIChatCompletionChunk.self, from: Data(line.utf8))
        }

        let combinedText = chunks.compactMap { $0.choices.first?.delta.content }.joined()
        #expect(combinedText == "Let me check that file. ")

        let toolDeltas = chunks.flatMap { $0.choices.first?.delta.toolCalls ?? [] }
        #expect(toolDeltas.count == 2)
        #expect(toolDeltas[0].index == 0)
        #expect(toolDeltas[0].id == "call_0")
        #expect(toolDeltas[0].type == "function")
        #expect(toolDeltas[0].function.name == "read")
        let fullArgs = toolDeltas.map(\.function.arguments).joined()
        #expect(fullArgs == "{\"path\":\"Package.swift\"}")

        let finalChunk = try #require(chunks.last)
        #expect(finalChunk.choices.first?.finishReason == "tool_calls")
        #expect(finalChunk.usage == OpenAIUsage(promptTokens: 42, completionTokens: 18, totalTokens: 60))
    }

    @Test func appleChatCompletionsNonStreamingJSONAssemblesMessageAndToolCalls() async throws {
        let backend = MockAppleBackend(script: [
            .contentDelta("Running shell command."),
            .toolCallDelta(index: 0, id: "call_0", name: "shell", argumentsDelta: "{\"command\":"),
            .toolCallDelta(index: 0, id: nil, name: nil, argumentsDelta: "\"uname -a\"}"),
            .usage(OpenAIUsage(promptTokens: 30, completionTokens: 12, totalTokens: 42)),
            .finish(reason: "tool_calls"),
        ])

        let server = UnkernelLLMServer(appleBackend: backend)
        let port = try await server.start()
        defer { Task { await server.stop() } }

        var req = URLRequest(url: try #require(URL(string: "http://127.0.0.1:\(port)/apple/v1/chat/completions")))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(
            OpenAIChatCompletionRequest(
                model: "apple-on-device",
                messages: [.user("What kernel is running?")],
                stream: false
            )
        )

        let (data, response) = try await URLSession.shared.data(for: req)
        let http = try #require(response as? HTTPURLResponse)
        #expect(http.statusCode == 200)

        let decoded = try JSONDecoder().decode(OpenAIChatCompletionResponse.self, from: data)
        #expect(decoded.object == "chat.completion")
        let choice = try #require(decoded.choices.first)
        #expect(choice.finishReason == "tool_calls")
        #expect(choice.message.content == "Running shell command.")
        #expect(choice.message.toolCalls?.count == 1)
        #expect(choice.message.toolCalls?.first?.id == "call_0")
        #expect(choice.message.toolCalls?.first?.index == nil)
        #expect(choice.message.toolCalls?.first?.function.name == "shell")
        #expect(choice.message.toolCalls?.first?.function.arguments == "{\"command\":\"uname -a\"}")
        #expect(decoded.usage == OpenAIUsage(promptTokens: 30, completionTokens: 12, totalTokens: 42))
    }

    @Test func appleChatCompletionsContextLengthExceededReturnsHTTP400ForBothStreamAndJSON() async throws {
        let backend = MockAppleBackend(
            error: UnkernelLLMError.contextLengthExceeded(
                tokenCount: 9500,
                contextSize: 8192,
                message: "Prompt exceeds 8192 token context window."
            )
        )

        let server = UnkernelLLMServer(appleBackend: backend)
        let port = try await server.start()
        defer { Task { await server.stop() } }

        for isStreaming in [true, false] {
            var req = URLRequest(url: try #require(URL(string: "http://127.0.0.1:\(port)/apple/v1/chat/completions")))
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONEncoder().encode(
                OpenAIChatCompletionRequest(
                    model: "apple-on-device",
                    messages: [.user("Way too long")],
                    stream: isStreaming
                )
            )

            let (data, response) = try await URLSession.shared.data(for: req)
            let http = try #require(response as? HTTPURLResponse)
            #expect(http.statusCode == 400)

            let err = try JSONDecoder().decode(OpenAIErrorEnvelope.self, from: data)
            #expect(err.error.code == "context_length_exceeded")
            #expect(err.error.type == "invalid_request_error")
        }
    }

    @Test func lanEndpointReturns503WhenUnconfigured() async throws {
        let server = UnkernelLLMServer(appleBackend: MockAppleBackend(), lanBaseURL: nil)
        let port = try await server.start()
        defer { Task { await server.stop() } }

        var req = URLRequest(url: try #require(URL(string: "http://127.0.0.1:\(port)/lan/v1/chat/completions")))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data("{\"model\":\"qwen3-coder:30b\",\"messages\":[]}".utf8)

        let (data, response) = try await URLSession.shared.data(for: req)
        let http = try #require(response as? HTTPURLResponse)
        #expect(http.statusCode == 503)

        let err = try JSONDecoder().decode(OpenAIErrorEnvelope.self, from: data)
        #expect(err.error.code == "lan_unconfigured")
    }

    @Test func lanStreamingPassThroughForwardsSSEAndHeadersToConfiguredServer() async throws {
        let sseChunks = [
            "data: {\"id\":\"lan-1\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"Hello \"}}]}\n\n",
            "data: {\"id\":\"lan-1\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"from Mac LAN!\"}}]}\n\n",
            "data: [DONE]\n\n",
        ]
        let mockLAN = MockLANUpstreamServer(sseChunks: sseChunks)
        let upstreamPort = try await mockLAN.start()
        defer { Task { await mockLAN.stop() } }

        let server = UnkernelLLMServer(appleBackend: MockAppleBackend())
        let serverPort = try await server.start()
        defer { Task { await server.stop() } }

        await server.configureLAN(
            baseURL: URL(string: "http://127.0.0.1:\(upstreamPort)/v1"),
            modelName: "qwen3-coder:30b",
            apiKey: "secret-lan-token"
        )

        // 1. Streaming /lan/v1/chat/completions pass-through
        var chatReq = URLRequest(url: try #require(URL(string: "http://127.0.0.1:\(serverPort)/lan/v1/chat/completions")))
        chatReq.httpMethod = "POST"
        chatReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        chatReq.httpBody = Data("{\"model\":\"qwen3-coder:30b\",\"stream\":true,\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}".utf8)

        let (chatData, chatResp) = try await URLSession.shared.data(for: chatReq)
        let chatHTTP = try #require(chatResp as? HTTPURLResponse)
        #expect(chatHTTP.statusCode == 200)
        #expect(chatHTTP.value(forHTTPHeaderField: "Content-Type")?.contains("text/event-stream") == true)

        let receivedSSE = try #require(String(data: chatData, encoding: .utf8))
        #expect(receivedSSE.contains("Hello "))
        #expect(receivedSSE.contains("from Mac LAN!"))
        #expect(receivedSSE.contains("data: [DONE]"))

        // 2. /lan/v1/models pass-through
        let modelsURL = try #require(URL(string: "http://127.0.0.1:\(serverPort)/lan/v1/models"))
        let (modelsData, modelsResp) = try await URLSession.shared.data(from: modelsURL)
        let modelsHTTP = try #require(modelsResp as? HTTPURLResponse)
        #expect(modelsHTTP.statusCode == 200)
        #expect(String(data: modelsData, encoding: .utf8)?.contains("qwen3-coder:30b") == true)

        // 3. /lan/v1/responses streaming pass-through
        var responsesReq = URLRequest(url: try #require(URL(string: "http://127.0.0.1:\(serverPort)/lan/v1/responses")))
        responsesReq.httpMethod = "POST"
        responsesReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        responsesReq.httpBody = Data("{\"model\":\"qwen3-coder:30b\",\"input\":\"ping\"}".utf8)
        let (responsesData, responsesResp) = try await URLSession.shared.data(for: responsesReq)
        let responsesHTTP = try #require(responsesResp as? HTTPURLResponse)
        #expect(responsesHTTP.statusCode == 200)
        #expect(String(data: responsesData, encoding: .utf8)?.contains("from Mac LAN!") == true)

        // Verify upstream received expected paths & Authorization header
        let captured = await mockLAN.capturedRequests
        #expect(captured.count == 3)
        #expect(captured[0].path == "/v1/chat/completions")
        #expect(captured[0].authorization == "Bearer secret-lan-token")
        #expect(captured[1].path == "/v1/models")
        #expect(captured[2].path == "/v1/responses")
    }

    @Test func serverStatusSnapshotAndStreamTrackLifecycleAndRequests() async throws {
        let server = UnkernelLLMServer(appleBackend: MockAppleBackend())
        let stream = await server.statusStream()

        var iterator = stream.makeAsyncIterator()
        let initial = await iterator.next()
        #expect(initial?.running == false)
        #expect(initial?.port == 0)

        let port = try await server.start()
        let started = await iterator.next()
        #expect(started?.running == true)
        #expect(started?.port == port)

        let healthURL = try #require(URL(string: "http://127.0.0.1:\(port)/health"))
        let (_, resp) = try await URLSession.shared.data(from: healthURL)
        #expect((resp as? HTTPURLResponse)?.statusCode == 200)

        let status = await server.currentStatus()
        #expect(status.running == true)
        #expect(status.port == port)
        #expect(status.appleStatus.available == true)

        await server.stop()
        let stopped = await server.currentStatus()
        #expect(stopped.running == false)
        #expect(stopped.port == 0)
    }

    @Test func serverStopResetsAppleBackendSession() async throws {
        let backend = MockAppleBackend()
        let server = UnkernelLLMServer(appleBackend: backend)
        _ = try await server.start()
        #expect(await backend.resetSessionCount == 0)

        await server.stop()
        #expect(await backend.resetSessionCount == 1)
    }

    @Test func timeoutErrorReturnsHTTP504AndMapsToLLMTimeoutCode() async throws {
        let timeoutErr = UnkernelLLMError.timeout("FoundationModels generation timed out after 60s")
        #expect(timeoutErr.httpStatus == 504)
        #expect(timeoutErr.openAIErrorEnvelope.error.code == "timeout")
        #expect(UnkernelTelemetry.errorCode(timeoutErr) == "llm_timeout")

        let backend = MockAppleBackend(error: timeoutErr)
        let server = UnkernelLLMServer(appleBackend: backend)
        let port = try await server.start()
        defer { Task { await server.stop() } }

        for isStreaming in [true, false] {
            var req = URLRequest(url: try #require(URL(string: "http://127.0.0.1:\(port)/apple/v1/chat/completions")))
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONEncoder().encode(
                OpenAIChatCompletionRequest(
                    model: "apple-on-device-advanced",
                    messages: [.user("Hello")],
                    stream: isStreaming
                )
            )

            let (data, response) = try await URLSession.shared.data(for: req)
            let http = try #require(response as? HTTPURLResponse)
            #expect(http.statusCode == 504)

            let envelope = try JSONDecoder().decode(OpenAIErrorEnvelope.self, from: data)
            #expect(envelope.error.code == "timeout")
            #expect(envelope.error.message.contains("timed out"))
        }
    }

    @Test func sequentialRequestsEmitDistinctUniqueFallbackToolCallIDs() async throws {
        let backend = MockAppleBackend(script: [
            .toolCallDelta(index: 0, id: nil, name: "shell", argumentsDelta: "{\"command\":\"pwd\"}"),
            .finish(reason: "tool_calls"),
        ])

        let server = UnkernelLLMServer(appleBackend: backend)
        let port = try await server.start()
        defer { Task { await server.stop() } }

        var emittedIDs: [String] = []
        for _ in 0..<2 {
            var req = URLRequest(url: try #require(URL(string: "http://127.0.0.1:\(port)/apple/v1/chat/completions")))
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONEncoder().encode(
                OpenAIChatCompletionRequest(
                    model: "apple-on-device-advanced",
                    messages: [.user("Print working directory")],
                    stream: false
                )
            )
            let (data, response) = try await URLSession.shared.data(for: req)
            let http = try #require(response as? HTTPURLResponse)
            #expect(http.statusCode == 200)
            let decoded = try JSONDecoder().decode(OpenAIChatCompletionResponse.self, from: data)
            let callID = try #require(decoded.choices.first?.message.toolCalls?.first?.id)
            #expect(callID.hasPrefix("call_"))
            #expect(callID.hasSuffix("_0"))
            #expect(callID.count <= 40)
            emittedIDs.append(callID)
        }

        #expect(emittedIDs.count == 2)
        #expect(emittedIDs[0] != emittedIDs[1])
    }

    private actor SlowCancellableAppleBackend: UnkernelAppleModelBackend {
        private(set) var streamTerminated = false

        func status() async -> UnkernelAppleModelStatus {
            UnkernelAppleModelStatus(
                available: true,
                reason: nil,
                variantName: "AFM 3 Core Advanced",
                contextSize: 8192,
                supportsToolCalling: true,
                supportsVision: true
            )
        }

        private func markTerminated() {
            streamTerminated = true
        }

        nonisolated func streamCompletion(_ request: OpenAIChatCompletionRequest) -> AsyncThrowingStream<OpenAIStreamEvent, Error> {
            AsyncThrowingStream { continuation in
                let worker = Task {
                    continuation.yield(.contentDelta("first token "))
                    do {
                        while !Task.isCancelled {
                            try await Task.sleep(for: .milliseconds(50))
                            continuation.yield(.contentDelta("chunk "))
                        }
                        continuation.finish(throwing: CancellationError())
                    } catch {
                        continuation.finish(throwing: CancellationError())
                    }
                }
                continuation.onTermination = { [weak self] _ in
                    worker.cancel()
                    Task { await self?.markTerminated() }
                }
            }
        }
    }

    @Test func clientDisconnectMidStreamCancelsBackendWithoutPollutingLastError() async throws {
        let backend = SlowCancellableAppleBackend()
        let server = UnkernelLLMServer(appleBackend: backend)
        let port = try await server.start()
        defer { Task { await server.stop() } }

        let bodyData = try JSONEncoder().encode(
            OpenAIChatCompletionRequest(
                model: "apple-on-device-advanced",
                messages: [.user("Stream forever")],
                stream: true
            )
        )
        let rawRequest =
            "POST /apple/v1/chat/completions HTTP/1.1\r\n" +
            "Host: 127.0.0.1:\(port)\r\n" +
            "Content-Type: application/json\r\n" +
            "Content-Length: \(bodyData.count)\r\n\r\n"
        var wireBytes = Data(rawRequest.utf8)
        wireBytes.append(bodyData)

        let queue = DispatchQueue(label: "com.capybaraharmony.cobalt.test.disconnect-client")
        let nwPort = try #require(NWEndpoint.Port(rawValue: port))
        let conn = NWConnection(host: .ipv4(.loopback), port: nwPort, using: .tcp)

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            final class ReadyGate: @unchecked Sendable {
                let lock = NSLock()
                var c: CheckedContinuation<Void, Error>?
                init(_ c: CheckedContinuation<Void, Error>) { self.c = c }
                func ok() { lock.lock(); let x = c; c = nil; lock.unlock(); x?.resume(returning: ()) }
                func fail(_ e: Error) { lock.lock(); let x = c; c = nil; lock.unlock(); x?.resume(throwing: e) }
            }
            let gate = ReadyGate(cont)
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    gate.ok()
                case let .failed(err):
                    gate.fail(err)
                default:
                    break
                }
            }
            conn.start(queue: queue)
        }

        // Send request and read the first SSE chunk, then abruptly cancel the client socket.
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            conn.send(content: wireBytes, completion: .contentProcessed { err in
                if let err { cont.resume(throwing: err) } else { cont.resume(returning: ()) }
            })
        }

        _ = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
            conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, err in
                if let err { cont.resume(throwing: err) } else { cont.resume(returning: data ?? Data()) }
            }
        }

        conn.forceCancel()

        // Wait up to 2s for the server to detect disconnect and cancel the backend stream
        for _ in 0..<100 {
            if await backend.streamTerminated { break }
            try await Task.sleep(for: .milliseconds(20))
        }

        #expect(await backend.streamTerminated == true)
        let status = await server.currentStatus()
        #expect(status.lastError == nil)
    }

    @Test func turnTelemetryTracksLoadingPrefillStreamingFailureAndClearError() async throws {
        let backend = MockAppleBackend(
            status: UnkernelAppleModelStatus(
                available: true,
                reason: nil,
                variantName: "AFM 3 Core Advanced",
                contextSize: 8192,
                supportsToolCalling: true,
                supportsVision: true
            ),
            script: [
                .loadingWeights(progress: 0.5),
                .prefilling,
                .contentDelta("hello "),
                .contentDelta("world"),
                .usage(OpenAIUsage(promptTokens: 10, completionTokens: 2, totalTokens: 12)),
                .finish(reason: "stop"),
            ]
        )
        let server = UnkernelLLMServer(appleBackend: backend)
        let port = try await server.start()
        defer { Task { await server.stop() } }

        let stream = await server.statusStream()
        let collector = Task { () -> [UnkernelLLMTurnPhase] in
            var seen: [UnkernelLLMTurnPhase] = []
            for await next in stream {
                if seen.last != next.turnTelemetry.phase {
                    seen.append(next.turnTelemetry.phase)
                }
                if seen.count >= 6 { break }
            }
            return seen
        }

        let url = try #require(URL(string: "http://127.0.0.1:\(port)/apple/v1/chat/completions"))
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(
            OpenAIChatCompletionRequest(
                model: "apple-on-device-advanced",
                messages: [.user("hi")],
                stream: true
            )
        )
        let (_, response) = try await URLSession.shared.data(for: req)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)

        let afterSuccess = await server.currentStatus()
        #expect(afterSuccess.turnTelemetry.phase == .idle)
        #expect(afterSuccess.turnTelemetry.errorSequence == 0)

        // Now trigger a backend error and verify errorSequence increments and clearLastError resets phase.
        await backend.setScript([], error: UnkernelLLMError.upstreamError(status: 500, message: "jinja.templateexception error 1"))
        let (_, errResponse) = try await URLSession.shared.data(for: req)
        #expect((errResponse as? HTTPURLResponse)?.statusCode == 500)

        let afterError = await server.currentStatus()
        #expect(afterError.turnTelemetry.errorSequence == 1)
        #expect(afterError.turnTelemetry.lastErrorStatusCode == 500)
        #expect(afterError.turnTelemetry.lastErrorMessage?.contains("jinja.templateexception") == true)
        if case let .failed(_, message, statusCode) = afterError.turnTelemetry.phase {
            #expect(message.contains("jinja.templateexception"))
            #expect(statusCode == 500)
        } else {
            Issue.record("Expected .failed turnTelemetry phase, got \(afterError.turnTelemetry.phase)")
        }

        await server.clearLastError()
        let afterClear = await server.currentStatus()
        #expect(afterClear.lastError == nil)
        #expect(afterClear.turnTelemetry.phase == .idle)
        #expect(afterClear.turnTelemetry.errorSequence == 1)

        collector.cancel()
        let phases = await collector.value
        #expect(phases.contains { if case .loadingWeights = $0 { return true }; return false })
    }
}
