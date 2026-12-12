import Foundation
import Testing
@testable import CobaltKit

@Suite struct UnkernelFxThreadStoreTests {
    private func makeTempStorageURL(name: String = "fx-threads.json") -> (baseDir: URL, fileURL: URL) {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("unkernel-fx-threads-test-\(UUID().uuidString)", isDirectory: true)
        return (base, base.appendingPathComponent(name))
    }

    private func makeRuntimeHarness(
        storageURL: URL
    ) throws -> (
        engine: UnkernelEngine,
        runtime: PreviewUnkernelRuntime,
        store: UnkernelACPStore,
        baseDir: URL
    ) {
        let base = storageURL.deletingLastPathComponent()
        let bridge = try UnkernelNinePBridge(
            ioRootURL: base.appendingPathComponent("io", isDirectory: true),
            libraryRootURL: base.appendingPathComponent("library", isDirectory: true)
        )
        let runtime = PreviewUnkernelRuntime()
        let engine = UnkernelEngine(
            runtime: runtime,
            nineP: bridge,
            autoRegisterLifecycle: false
        )
        let client = UnkernelACPClient(
            engine: engine,
            requestTimeoutSeconds: 5,
            promptTimeoutSeconds: 10
        )
        let threadStore = UnkernelFxThreadStore(storageURL: storageURL)
        let acpStore = MainActor.assumeIsolated {
            UnkernelACPStore(client: client, threadStore: threadStore)
        }
        return (engine, runtime, acpStore, base)
    }

    private func installSimpleResponder(
        on runtime: PreviewUnkernelRuntime,
        supportsLoadSession: Bool = false,
        failLoadSession: Bool = false,
        sessionPrefix: String = "sess",
        onPrompt: (@Sendable (String, String) async -> String)? = nil
    ) async {
        actor Counter {
            var next = 0
            func bump() -> Int { next += 1; return next }
        }
        let counter = Counter()

        await runtime.setACPSendHandler { [weak runtime] pipeId, line in
            guard let runtime,
                  let data = line.data(using: .utf8),
                  let req = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let method = req["method"] as? String
            else { return }

            func send(_ obj: [String: Any]) async {
                guard let d = try? JSONSerialization.data(withJSONObject: obj),
                      let s = String(data: d, encoding: .utf8)
                else { return }
                await runtime.simulateACPMessage(sessionId: pipeId, line: s)
            }

            switch method {
            case "initialize":
                await send([
                    "jsonrpc": "2.0",
                    "id": req["id"] as Any,
                    "result": [
                        "protocolVersion": 1,
                        "agentInfo": ["name": "fx-test", "version": "1.0.0"],
                        "agentCapabilities": ["loadSession": supportsLoadSession],
                    ],
                ])

            case "session/load":
                if failLoadSession {
                    await send([
                        "jsonrpc": "2.0",
                        "id": req["id"] as Any,
                        "error": ["code": -32004, "message": "Session not found"],
                    ])
                } else {
                    let params = req["params"] as? [String: Any]
                    let sid = (params?["sessionId"] as? String) ?? "\(sessionPrefix)-loaded"
                    await send([
                        "jsonrpc": "2.0",
                        "id": req["id"] as Any,
                        "result": ["sessionId": sid],
                    ])
                }

            case "session/new":
                let n = await counter.bump()
                await send([
                    "jsonrpc": "2.0",
                    "id": req["id"] as Any,
                    "result": ["sessionId": "\(sessionPrefix)-\(n)"],
                ])

            case "session/prompt":
                let params = req["params"] as? [String: Any]
                let sid = (params?["sessionId"] as? String) ?? "\(sessionPrefix)-1"
                let promptArr = params?["prompt"] as? [[String: Any]]
                let promptText = (promptArr?.first?["text"] as? String) ?? ""
                let replyText: String
                if let onPrompt {
                    replyText = await onPrompt(sid, promptText)
                } else {
                    replyText = "Echo: \(promptText)"
                }
                await send([
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": [
                        "sessionId": sid,
                        "update": [
                            "sessionUpdate": "agent_message_chunk",
                            "content": ["type": "text", "text": replyText],
                        ],
                    ],
                ])
                await send([
                    "jsonrpc": "2.0",
                    "id": req["id"] as Any,
                    "result": ["stopReason": "end_turn"],
                ])

            default:
                break
            }
        }
    }

    // MARK: - 1. Auto-Titling & Preview Formatting

    @Test func autoTitleStripsMarkdownCollapsesWhitespaceAndTruncatesAtWordBoundary() {
        #expect(UnkernelFxThread.autoTitle(from: "   \n  ") == UnkernelFxThread.defaultTitle)
        #expect(UnkernelFxThread.autoTitle(from: "### check\n  cobalt   services") == "check cobalt services")
        #expect(UnkernelFxThread.autoTitle(from: "- level latest video -14 lufs") == "level latest video -14 lufs")

        let longPrompt = "transcode the latest vertical clip in /mnt/io to 1080x1920 h264 with -14 lufs audio normalization"
        let titled = UnkernelFxThread.autoTitle(from: longPrompt, maxLength: 40)
        #expect(titled.count <= 40)
        #expect(titled.hasSuffix("…"))
        #expect(!titled.contains("  "))
    }

    @Test func cleanTitleRejectsWhitespaceAndCapsLength() {
        #expect(UnkernelFxThread.cleanTitle("   \n\t ") == nil)
        #expect(UnkernelFxThread.cleanTitle("  Audio\nMastering  ") == "Audio Mastering")
        let huge = String(repeating: "a", count: 120)
        #expect(UnkernelFxThread.cleanTitle(huge)?.count == 80)
    }

    // MARK: - 2. Disk Persistence & Sanitization Across Fresh Store Instances

    @Test func threadStorePersistsFullTranscriptAndSanitizesInterruptedStreamsOnReload() async throws {
        let (baseDir, fileURL) = makeTempStorageURL()
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let store1 = UnkernelFxThreadStore(storageURL: fileURL)
        let created = await store1.createThread(
            cwd: "/mnt/io/reels",
            preset: .onDeviceMLX,
            modelLabel: "qwen3-4b"
        )

        let toolCall = UnkernelACPToolCall(
            id: "tc-1",
            title: "Normalize audio",
            kind: "execute",
            status: .completed,
            command: "ffmpeg -i /mnt/io/in.mp4 /mnt/io/out.mp4",
            output: "wrote /mnt/io/out.mp4",
            elapsedMs: 512,
            artifactPaths: ["/mnt/io/out.mp4"]
        )
        let planStep = UnkernelACPPlanStep(id: "p-1", content: "Measure LUFS", status: .completed)
        let messages: [UnkernelACPMessage] = [
            UnkernelACPMessage(id: "u-1", role: .user, text: "level latest video to -14 lufs"),
            UnkernelACPMessage(
                id: "a-1",
                role: .assistant,
                text: "Normalized clip saved to /mnt/io/out.mp4",
                thought: "Using loudnorm filter in two passes.",
                toolCalls: [toolCall],
                plan: [planStep],
                artifactPaths: ["/mnt/io/out.mp4"],
                isStreaming: true // Simulate crash mid-stream
            ),
        ]

        let saved = try #require(await store1.upsertThreadState(
            threadId: created.id,
            messages: messages,
            acpSessionId: "sess-persisted-42",
            cwd: "/mnt/io/reels",
            lastError: "transient warning",
            preset: .onDeviceMLX,
            modelLabel: "qwen3-4b"
        ))
        #expect(saved.title == "level latest video to -14 lufs")
        #expect(!saved.hasCustomTitle)
        #expect(saved.previewText == "Normalized clip saved to /mnt/io/out.mp4")

        // Reload in a brand-new UnkernelFxThreadStore instance pointing at the same file
        let store2 = UnkernelFxThreadStore(storageURL: fileURL)
        let reloaded = await store2.loadIfNeeded()
        #expect(reloaded.isLoaded)
        #expect(reloaded.threads.count == 1)
        #expect(reloaded.activeThreadId == created.id)

        let restored = try #require(reloaded.activeThread)
        #expect(restored.id == created.id)
        #expect(restored.title == "level latest video to -14 lufs")
        #expect(restored.cwd == "/mnt/io/reels")
        #expect(restored.acpSessionId == "sess-persisted-42")
        #expect(restored.lastPreset == .onDeviceMLX)
        #expect(restored.lastModelLabel == "qwen3-4b")
        #expect(restored.lastError == "transient warning")
        #expect(restored.messages.count == 2)
        #expect(restored.messages[1].thought == "Using loudnorm filter in two passes.")
        #expect(restored.messages[1].toolCalls == [toolCall])
        #expect(restored.messages[1].plan == [planStep])
        #expect(restored.messages[1].artifactPaths == ["/mnt/io/out.mp4"])
        // Interrupted streaming flag must be cleared on reload
        #expect(restored.messages[1].isStreaming == false)
    }

    // MARK: - 3. Multi-Thread Creation, Switching, Renaming, Deletion & Reload

    @MainActor
    @Test func multiThreadLifecyclePersistsAcrossFreshACPStoreInstances() async throws {
        let (baseDir, fileURL) = makeTempStorageURL()
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let (_, runtime, acpStore, _) = try makeRuntimeHarness(storageURL: fileURL)
        await installSimpleResponder(on: runtime)

        acpStore.startObserving()
        defer { acpStore.stopObserving() }
        acpStore.updateModelContext(preset: .appleLocal, modelLabel: "apple local")

        // Turn 1 lazily creates Thread A and auto-titles it
        _ = try await acpStore.sendPrompt("check cobalt services")
        let threadA = try #require(acpStore.activeThread)
        #expect(threadA.title == "check cobalt services")
        #expect(threadA.messages.count == 2)
        #expect(threadA.lastPreset == .appleLocal)
        #expect(threadA.lastModelLabel == "apple local")

        // Create Thread B without losing Thread A
        let threadB = await acpStore.createNewThread(cwd: "/mnt/io")
        #expect(threadB.id != threadA.id)
        #expect(acpStore.snapshot.messages.isEmpty)
        #expect(acpStore.threads.count == 2)

        _ = try await acpStore.sendPrompt("list /mnt/io files")
        let updatedB = try #require(acpStore.activeThread)
        #expect(updatedB.id == threadB.id)
        #expect(updatedB.title == "list /mnt/io files")
        #expect(updatedB.messages.count == 2)

        // Rename Thread A — custom title must stick
        let renamedA = try #require(await acpStore.renameThread(id: threadA.id, title: "Service Diagnostics"))
        #expect(renamedA.title == "Service Diagnostics")
        #expect(renamedA.hasCustomTitle)

        // Switch back to Thread A — full transcript restores immediately
        await acpStore.selectThread(id: threadA.id)
        #expect(acpStore.activeThreadId == threadA.id)
        #expect(acpStore.snapshot.messages.count == 2)
        #expect(acpStore.snapshot.messages.first?.text == "check cobalt services")

        // Send a follow-up in Thread A — custom title must NOT be overwritten
        _ = try await acpStore.sendPrompt("restart ffmpeg service")
        #expect(acpStore.activeThread?.title == "Service Diagnostics")
        #expect(acpStore.snapshot.messages.count == 4)

        // Cold restart: fresh UnkernelACPStore reading the same file restores Thread A & Thread B
        let (_, runtime2, restartedStore, _) = try makeRuntimeHarness(storageURL: fileURL)
        await installSimpleResponder(on: runtime2)
        await restartedStore.loadThreadsIfNeeded()
        defer { restartedStore.stopObserving() }

        #expect(restartedStore.threads.count == 2)
        #expect(restartedStore.activeThreadId == threadA.id)
        #expect(restartedStore.activeThread?.title == "Service Diagnostics")
        #expect(restartedStore.snapshot.messages.count == 4)
        #expect(restartedStore.snapshot.state == .idle) // Restoring history never boots VM eagerly

        // Deleting active Thread A automatically falls back to Thread B
        await restartedStore.deleteThread(id: threadA.id)
        #expect(restartedStore.threads.count == 1)
        #expect(restartedStore.activeThreadId == threadB.id)
        #expect(restartedStore.snapshot.messages.first?.text == "list /mnt/io files")

        // Deleting the last remaining thread leaves a clean empty state
        await restartedStore.deleteThread(id: threadB.id)
        #expect(restartedStore.threads.isEmpty)
        #expect(restartedStore.activeThreadId == nil)
        #expect(restartedStore.snapshot.messages.isEmpty)
    }

    // MARK: - 4. Seamless Continuation (session/load vs Context Recap Hydration)

    @MainActor
    @Test func resumingSavedThreadInjectsCompactContextRecapWhenLoadSessionUnsupported() async throws {
        let (baseDir, fileURL) = makeTempStorageURL()
        defer { try? FileManager.default.removeItem(at: baseDir) }

        actor PromptRecorder {
            var prompts: [String] = []
            func record(_ text: String) { prompts.append(text) }
            func all() -> [String] { prompts }
        }
        let recorder = PromptRecorder()

        // Pre-populate disk with a saved thread from a previous app session
        let seedStore = UnkernelFxThreadStore(storageURL: fileURL)
        let seed = await seedStore.createThread(title: "Video Pipeline", cwd: "/mnt/io")
        _ = await seedStore.upsertThreadState(
            threadId: seed.id,
            messages: [
                UnkernelACPMessage(id: "u1", role: .user, text: "probe /mnt/io/clip.mov"),
                UnkernelACPMessage(
                    id: "a1",
                    role: .assistant,
                    text: "clip.mov is 1080x1920 60fps AAC stereo.",
                    artifactPaths: ["/mnt/io/clip.mov"]
                ),
            ],
            acpSessionId: "old-expired-session",
            cwd: "/mnt/io",
            lastError: nil,
            preset: .onDeviceMLX,
            modelLabel: "qwen3-4b"
        )

        let (_, runtime, acpStore, _) = try makeRuntimeHarness(storageURL: fileURL)
        await installSimpleResponder(on: runtime, supportsLoadSession: false) { _, promptText in
            await recorder.record(promptText)
            return "Done."
        }

        await acpStore.loadThreadsIfNeeded()
        defer { acpStore.stopObserving() }
        #expect(acpStore.snapshot.messages.count == 2)

        // First prompt after reload must hydrate via compact context recap over the wire
        _ = try await acpStore.sendPrompt("now normalize audio to -14 lufs")
        // Second prompt in the same live session must send raw text without repeating recap
        _ = try await acpStore.sendPrompt("export thumbnail webp too")

        let wirePrompts = await recorder.all()
        #expect(wirePrompts.count == 2)
        #expect(wirePrompts[0].contains("[Prior conversation context from this thread]"))
        #expect(wirePrompts[0].contains("probe /mnt/io/clip.mov"))
        #expect(wirePrompts[0].contains("clip.mov is 1080x1920 60fps AAC stereo."))
        #expect(wirePrompts[0].contains("now normalize audio to -14 lufs"))

        #expect(wirePrompts[1] == "export thumbnail webp too")

        // Meanwhile the UI transcript shows ONLY the clean user messages (no synthetic recap text)
        let userTexts = acpStore.snapshot.messages.filter { $0.role == .user }.map(\.text)
        #expect(userTexts == [
            "probe /mnt/io/clip.mov",
            "now normalize audio to -14 lufs",
            "export thumbnail webp too",
        ])
    }

    @MainActor
    @Test func resumingSavedThreadUsesNativeSessionLoadWhenAgentSupportsIt() async throws {
        let (baseDir, fileURL) = makeTempStorageURL()
        defer { try? FileManager.default.removeItem(at: baseDir) }

        actor PromptRecorder {
            var prompts: [String] = []
            func record(_ text: String) { prompts.append(text) }
            func all() -> [String] { prompts }
        }
        let recorder = PromptRecorder()

        let seedStore = UnkernelFxThreadStore(storageURL: fileURL)
        let seed = await seedStore.createThread(title: "Resumable", cwd: "/mnt/io")
        _ = await seedStore.upsertThreadState(
            threadId: seed.id,
            messages: [
                UnkernelACPMessage(id: "u1", role: .user, text: "hello"),
                UnkernelACPMessage(id: "a1", role: .assistant, text: "hi there"),
            ],
            acpSessionId: "sess-resumable-99",
            cwd: "/mnt/io",
            lastError: nil,
            preset: .appleLocal,
            modelLabel: "apple local"
        )

        let (_, runtime, acpStore, _) = try makeRuntimeHarness(storageURL: fileURL)
        await installSimpleResponder(on: runtime, supportsLoadSession: true, failLoadSession: false) { _, promptText in
            await recorder.record(promptText)
            return "Resumed cleanly."
        }

        await acpStore.loadThreadsIfNeeded()
        defer { acpStore.stopObserving() }

        _ = try await acpStore.sendPrompt("what did I say earlier?")

        // Confirm `session/load` was sent with the saved sessionId
        let sentLines = await runtime.acpSentLines.map(\.line)
        let methods = sentLines.compactMap { line -> String? in
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return nil }
            return obj["method"] as? String
        }
        #expect(methods.contains("session/load"))
        #expect(!methods.contains("session/new"))
        #expect(acpStore.snapshot.acpSessionId == "sess-resumable-99")

        // Native session/load succeeded -> prompt goes over the wire without recap wrapper
        let wirePrompts = await recorder.all()
        #expect(wirePrompts == ["what did I say earlier?"])
    }

    // MARK: - 5. AppLifecycle Background Flush

    @MainActor
    @Test func appLifecycleBackgroundEventPersistsActiveThreadToDisk() async throws {
        let (baseDir, fileURL) = makeTempStorageURL()
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let (_, runtime, acpStore, _) = try makeRuntimeHarness(storageURL: fileURL)
        await installSimpleResponder(on: runtime)

        let lifecycle = AppLifecycle()
        acpStore.registerLifecycle(with: lifecycle)
        acpStore.startObserving()
        defer { acpStore.stopObserving() }

        // Drive client directly (bypassing store.sendPrompt) and trigger AppLifecycle background event
        _ = try await acpStore.client.sendPrompt("persist me on background")
        lifecycle.feed(.didEnterBackground)

        // Wait briefly for the async Task kicked off by AppLifecycle to flush disk
        let verifier = UnkernelFxThreadStore(storageURL: fileURL)
        var reloaded = UnkernelFxThreadsSnapshot.initial
        for _ in 0..<50 {
            reloaded = await verifier.reload()
            if reloaded.threads.first?.messages.count == 2 { break }
            try await Task.sleep(for: .milliseconds(15))
        }

        #expect(reloaded.threads.count == 1)
        #expect(reloaded.threads.first?.title == "persist me on background")
        #expect(reloaded.threads.first?.messages.count == 2)
    }
}
