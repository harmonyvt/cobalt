import Foundation
import Synchronization
import Testing
@testable import CobaltKit

/// Records every body it is asked to send and answers from a script (then 202 forever).
final class FakeTelemetryTransport: TelemetryTransport, Sendable {
    private struct State {
        var bodies: [Data] = []
        var script: [Result<TelemetryHTTPResponse, URLError>] = []
    }
    private let state = Mutex(State())

    init(script: [Result<TelemetryHTTPResponse, URLError>] = []) { state.withLock { $0.script = script } }

    var bodies: [Data] { state.withLock { $0.bodies } }
    var calls: Int { state.withLock { $0.bodies.count } }

    func send(_ body: Data) async throws -> TelemetryHTTPResponse {
        let next = state.withLock { s -> Result<TelemetryHTTPResponse, URLError>? in
            s.bodies.append(body)
            return s.script.isEmpty ? nil : s.script.removeFirst()
        }
        switch next {
        case .success(let r): return r
        case .failure(let e): throw e
        case nil: return TelemetryHTTPResponse(status: 202)
        }
    }

    /// The decoded JSON of each body.
    func objects() throws -> [[String: Any]] {
        try bodies.map { try #require(try JSONSerialization.jsonObject(with: $0) as? [String: Any]) }
    }
}

/// A value several closures share (a `Mutex` itself cannot be captured).
final class LockedBox<T: Sendable>: Sendable {
    private let value: Mutex<T>
    init(_ initial: T) { value = Mutex(initial) }
    func withLock<R>(_ body: (inout T) -> R) -> R { value.withLock { body(&$0) } }
}

@Suite("telemetry uploader")
struct TelemetryUploaderTests {
    static let key = "7c1f2a60-4b0e-4d2f-9a53-3f1d8e9b6a21"
    static let info = TelemetryAppInfo(version: "1.2", build: "3", platform: "ios", os: "iOS 26.0", device: "iPhone17,1", process: .app)

    private func runtime(_ process: TelemetryProcess = .app) throws -> TelemetryRuntime {
        TelemetryRuntime(directory: try makeTempDirectory(), process: process, mirrorToOSLog: false)
    }

    private func uploader(
        _ rt: TelemetryRuntime, gate: @escaping @Sendable () async -> TelemetryGate,
        now: @escaping @Sendable () -> Date = { Date() }
    ) -> TelemetryUploader {
        TelemetryUploader(
            log: rt.log, crashes: rt.crashes, stateURL: rt.uploadStateURL, app: { Self.info }, install: { "install-uuid" },
            gate: gate, now: now)
    }

    private func allowed(_ t: FakeTelemetryTransport) -> @Sendable () async -> TelemetryGate {
        { .allowed(transport: t, secrets: [Self.key]) }
    }

    private func log(_ rt: TelemetryRuntime, _ n: Int, process: TelemetryProcess = .app) {
        for i in 0..<n { rt.log.log(.info, .pipeline, "event \(i)") }
        rt.log.flush()
    }

    private func crash(_ n: Int, payload: Data? = Data(#"{"k":1}"#.utf8)) -> PendingCrash {
        PendingCrash(record: CrashRecord(id: "c\(n)", ts: Int64(n), kind: .crash, summary: "s", events: [], hasPayload: payload != nil), payload: payload)
    }

    private func storedEvents(_ n: Int, process: TelemetryProcess = .app, msg: String = "m") -> [StoredEvent] {
        (0..<n).map { StoredEvent(i: "r.\($0)", p: process, e: TelemetryEvent(ts: Int64($0), level: .info, cat: .app, msg: msg)) }
    }

    // MARK: batching

    @Test func splitsByEventCountCrashCountAndProcess() {
        let events = storedEvents(1_200)
        let crashes = (0..<25).map { crash($0) }
        let batches = TelemetryBatcher.split(events: events, crashes: crashes)
        // crashes first, ten at a time; then events, 500 at a time
        #expect(batches.map { $0.crashes.count } == [10, 10, 5, 0, 0, 0])
        #expect(batches.map { $0.events.count } == [0, 0, 0, 500, 500, 200])
        #expect(batches.flatMap(\.events).map(\.i) == events.map(\.i))      // nothing lost, nothing doubled, in order

        let mixed = storedEvents(3) + storedEvents(2, process: .share).map { var e = $0; e.i = "s.\(e.i)"; return e }
        let split = TelemetryBatcher.split(events: mixed, crashes: [])
        #expect(split.map(\.process) == [.app, .share])                     // a batch names one process
    }

    @Test func splitsByBodySize() {
        let events = storedEvents(300, msg: String(repeating: "x", count: 250))
        let limits = TelemetryBatcher.Limits(events: 500, crashes: 10, bodyBytes: 20_000)
        let batches = TelemetryBatcher.split(events: events, crashes: [], limits: limits)
        #expect(batches.count > 3)
        #expect(batches.flatMap(\.events).count == 300)
        let info = Self.info
        for batch in batches {
            let body = try? TelemetryBody.encode(batch: batch, app: info, install: "i")
            #expect((body?.count ?? .max) <= 20_000)
        }
        // big crash payloads: each is its own request when two do not fit together
        let big = (0..<3).map { crash($0, payload: Data(#"{"p":""#.utf8) + Data(repeating: 0x61, count: 12_000) + Data(#""}"#.utf8)) }
        #expect(TelemetryBatcher.split(events: [], crashes: big, limits: limits).map { $0.crashes.count } == [1, 1, 1])
    }

    @Test func aSingleOversizedCrashStillFormsABatch() {
        let huge = crash(1, payload: Data(#"{"p":""#.utf8) + Data(repeating: 0x61, count: 50_000) + Data(#""}"#.utf8))
        let batch = TelemetryBatcher.next(events: [], crashes: [huge], limits: .init(events: 500, crashes: 10, bodyBytes: 10_000))
        #expect(batch?.crashes.count == 1)
    }

    // MARK: the wire

    @Test func theBodyIsTheContractsShape() async throws {
        let rt = try runtime()
        rt.log.log(.warn, .upload, "upload failed", data: ["code": "error.x", "bytes": 12])
        rt.crashes.add(CrashRecord(id: "ue-1", ts: 9, kind: .uncleanExit, summary: "gone", events: [TelemetryEvent(ts: 1, level: .info, cat: .app, msg: "e")], hasPayload: false), payload: nil)
        let t = FakeTelemetryTransport()
        let result = await uploader(rt, gate: allowed(t)).upload()
        #expect(result == TelemetrySendResult(.done, events: 1, crashes: 1))
        let bodies = try t.objects()
        #expect(bodies.count == 2)                                          // crashes alone, then events
        for body in bodies {
            let app = try #require(body["app"] as? [String: Any])
            #expect(app["version"] as? String == "1.2")
            #expect(app["build"] as? String == "3")
            #expect(app["platform"] as? String == "ios")
            #expect(app["os"] as? String == "iOS 26.0")
            #expect(app["device"] as? String == "iPhone17,1")
            #expect(app["process"] as? String == "app")
            #expect(body["install"] as? String == "install-uuid")
            #expect(body["events"] is [Any])
            #expect(body["crashes"] is [Any])
        }
        let crash = try #require((bodies[0]["crashes"] as? [[String: Any]])?.first)
        #expect(crash["kind"] as? String == "unclean_exit")
        #expect(crash["summary"] as? String == "gone")
        #expect(crash["ts"] as? Int == 9)
        #expect(crash["payload"] is NSNull)
        let event = try #require((bodies[1]["events"] as? [[String: Any]])?.first)
        #expect(event["level"] as? String == "warn")
        #expect(event["cat"] as? String == "upload")
        #expect(event["msg"] as? String == "upload failed")
        #expect((event["data"] as? [String: Any])?["code"] as? String == "error.x")
        #expect((event["data"] as? [String: Any])?["bytes"] as? Int == 12)
        #expect(event["ts"] is Int)
    }

    @Test func eventsFromAnotherProcessGoInTheirOwnBatchLabelledSo() async throws {
        let dir = try makeTempDirectory()
        let appRT = TelemetryRuntime(directory: dir, process: .app, mirrorToOSLog: false)
        let shareLog = TelemetryLog(directory: dir, process: .share, mirrorToOSLog: false)
        appRT.log.log(.info, .app, "from the app")
        shareLog.log(.info, .share, "from the share sheet")
        shareLog.flush()
        let t = FakeTelemetryTransport()
        _ = await uploader(appRT, gate: allowed(t)).upload()
        let processes = try t.objects().map { ($0["app"] as? [String: Any])?["process"] as? String }
        #expect(Set(processes.compactMap { $0 }) == ["app", "share"])
    }

    // MARK: accepted → gone; failure → kept

    @Test func acceptedEventsAndCrashesAreNotSentAgain() async throws {
        let rt = try runtime()
        log(rt, 30)
        rt.crashes.add(CrashRecord(id: "c1", ts: 1, kind: .hang, summary: "h", events: [], hasPayload: false), payload: nil)
        let t = FakeTelemetryTransport()
        let up = uploader(rt, gate: allowed(t))
        let first = await up.upload()
        #expect(first.outcome == .done)
        #expect(first.events == 30)
        #expect(first.crashes == 1)
        #expect(rt.crashes.count == 0)                                      // deleted once accepted
        let calls = t.calls
        let second = await up.upload()
        #expect(second.outcome == .nothingToSend)
        #expect(t.calls == calls)                                           // and not a request more
        let pending = await up.pendingCounts()
        #expect(pending.events == 0)
        // new events after that are sent, the old ones are not
        rt.log.log(.info, .app, "later")
        let third = await up.upload()
        #expect(third.events == 1)
    }

    @Test func theSentMarkSurvivesARelaunch() async throws {
        let rt = try runtime()
        log(rt, 5)
        let t = FakeTelemetryTransport()
        _ = await uploader(rt, gate: allowed(t)).upload()
        let again = await uploader(rt, gate: allowed(t)).upload()            // a new uploader reads the state file
        #expect(again.outcome == .nothingToSend)
    }

    @Test func aFailureKeepsEverythingAndBacksOffExponentially() async throws {
        let rt = try runtime()
        log(rt, 10)
        rt.crashes.add(CrashRecord(id: "c1", ts: 1, kind: .crash, summary: "c", events: [], hasPayload: false), payload: nil)
        let clock = LockedBox(Date(timeIntervalSince1970: 1_800_000_000))
        let now: @Sendable () -> Date = { clock.withLock { $0 } }
        let t = FakeTelemetryTransport(script: [
            .success(.init(status: 500)), .success(.init(status: 500)), .failure(URLError(.notConnectedToInternet)),
        ])
        let up = uploader(rt, gate: allowed(t), now: now)

        let r1 = await up.upload()
        #expect(r1.outcome == .failed(code: "http.500"))
        #expect(rt.crashes.count == 1)                                      // kept
        let pending = await up.pendingCounts()
        #expect(pending.events >= 10)                                       // plus the note the failure itself logged
        #expect(pending.crashes == 1)
        // inside the 30 s backoff nothing is sent...
        clock.withLock { $0 = $0.addingTimeInterval(10) }
        let blocked = await up.upload()
        #expect(blocked.outcome == .backingOff(until: Date(timeIntervalSince1970: 1_800_000_030)))
        #expect(t.calls == 1)
        // ...after it, the next failure doubles the wait (60 s)
        clock.withLock { $0 = Date(timeIntervalSince1970: 1_800_000_031) }
        let r2 = await up.upload()
        #expect(r2.outcome == .failed(code: "http.500"))
        #expect((await up.upload()).outcome == .backingOff(until: Date(timeIntervalSince1970: 1_800_000_031 + 60)))
        // a manual send ignores the wait; a network failure is a failure too (120 s now)
        let manual = await up.upload(force: true)
        #expect(manual.outcome == .failed(code: "network"))
        #expect((await up.upload()).outcome == .backingOff(until: Date(timeIntervalSince1970: 1_800_000_031 + 120)))
        // and when the server finally answers, everything goes and the backoff resets
        let ok = await up.upload(force: true)
        #expect(ok.outcome == .done)
        #expect(ok.events >= 10)
        #expect(rt.crashes.count == 0)
        rt.log.log(.info, .app, "after")
        #expect((await up.upload()).outcome == .done)                       // no wait left over
    }

    @Test func backoffDoublesFromThirtySecondsUpToAnHour() {
        #expect([1, 2, 3, 4, 8, 20].map { TelemetryUploader.backoff(afterFailures: $0) } == [30, 60, 120, 240, 3_600, 3_600])
    }

    @Test func aRetryAfterFromTheServerIsHonoured() async throws {
        let rt = try runtime()
        log(rt, 3)
        let t = FakeTelemetryTransport(script: [.success(.init(status: 429, errorCode: "error.telemetry.rate_limited", retryAfter: 600))])
        let clock = LockedBox(Date(timeIntervalSince1970: 1_800_000_000))
        let up = uploader(rt, gate: allowed(t), now: { clock.withLock { $0 } })
        #expect((await up.upload()).outcome == .failed(code: "error.telemetry.rate_limited"))
        #expect((await up.upload()).outcome == .backingOff(until: Date(timeIntervalSince1970: 1_800_000_600)))
    }

    @Test func aPartialRunKeepsWhatWasAcceptedAndRetriesTheRest() async throws {
        let rt = try runtime()
        log(rt, 1_100)
        // first batch (500) accepted, second refused
        let t = FakeTelemetryTransport(script: [.success(.init(status: 202)), .success(.init(status: 503))])
        let up = uploader(rt, gate: allowed(t))
        let r = await up.upload()
        #expect(r.outcome == .failed(code: "http.503"))
        #expect(r.events == 500)
        #expect((await up.pendingCounts()).events >= 600)
        let rest = await up.upload(force: true)
        #expect(rest.outcome == .done)
        #expect(rest.events >= 600)
    }

    @Test func aRejectedBatchIsDroppedSoItCannotWedgeTheQueue() async throws {
        let rt = try runtime()
        rt.crashes.add(CrashRecord(id: "bad", ts: 1, kind: .crash, summary: "c", events: [], hasPayload: false), payload: nil)
        log(rt, 4)
        let t = FakeTelemetryTransport(script: [.success(.init(status: 400, errorCode: "error.telemetry.invalid"))])
        let r = await uploader(rt, gate: allowed(t)).upload()
        #expect(r.outcome == .done)                                         // the events behind it still went
        #expect(r.events == 4)
        #expect(rt.crashes.count == 0)
    }

    @Test func aTooLargeAnswerShrinksTheBatches() async throws {
        let rt = try runtime()
        for n in 0..<1_200 { rt.log.log(.info, .app, "event \(n) " + String(repeating: "q", count: 200)) }
        rt.log.flush()
        let t = FakeTelemetryTransport(script: [.success(.init(status: 413, errorCode: "error.telemetry.too_large"))])
        let r = await uploader(rt, gate: allowed(t)).upload()
        #expect(r.outcome == .done)
        #expect(r.events == 1_200)
        let sizes = t.bodies.map(\.count)
        #expect(sizes.count > 2)
        #expect(sizes[1] < sizes[0])                                        // smaller after the 413
    }

    // MARK: nothing leaves when it must not

    @Test func serverWithoutTelemetryDisabledOrWithoutAKeyMeansNoNetwork() async throws {
        let rt = try runtime()
        log(rt, 20)
        let t = FakeTelemetryTransport()
        for (gate, expected) in [
            (TelemetryGate.unsupported, TelemetrySendResult.Outcome.unsupported),
            (.disabled, .disabled), (.noKey, .noKey),
        ] {
            let result = await uploader(rt, gate: { gate }).upload(force: true)
            #expect(result.outcome == expected)
        }
        #expect(t.calls == 0)
        // nothing was marked sent either: it all goes once allowed
        let later = await uploader(rt, gate: allowed(t)).upload()
        #expect(later.events == 20)
    }

    @MainActor
    @Test func theServiceReadsTheToggleTheCapabilityAndTheKeyAtUploadTime() async throws {
        let rt = try runtime()
        log(rt, 6)
        let defaults = UserDefaults(suiteName: "cobaltkit.tests.\(UUID().uuidString)")!
        let settings = Settings(defaults: defaults, keychain: .memory())
        var caps = Capabilities.unknown
        caps.kind = .fork
        let capsBox = LockedBox(caps)
        let t = FakeTelemetryTransport()
        let service = TelemetryService(
            runtime: rt, settings: settings, capabilities: { capsBox.withLock { $0 } },
            makeTransport: { _, _ in t }, app: Self.info, install: { "i" })

        #expect(settings.sendTelemetry)                                      // on by default
        #expect(await service.sendNow().outcome == .unsupported)             // the server does not say it takes logs
        #expect(t.calls == 0)

        capsBox.withLock { $0.telemetry = true }
        #expect(await service.sendNow().outcome == .noKey)                   // no key yet
        try settings.setAPIKey(pasted: Self.key)
        settings.sendTelemetry = false
        #expect(await service.sendNow().outcome == .disabled)                // the owner said no
        #expect(t.calls == 0)

        settings.sendTelemetry = true
        let sent = await service.sendNow()
        #expect(sent.outcome == .done)
        #expect(sent.events >= 6)
        #expect(t.calls >= 1)
        // and the key itself is nowhere in what went out
        #expect(t.bodies.allSatisfy { $0.range(of: Data(Self.key.utf8)) == nil })
    }

    @MainActor
    @Test func theLifecycleMarksRunningUntilTerminateAndUploadsWhenActive() async throws {
        let rt = try runtime()
        log(rt, 3)
        let settings = Settings(defaults: UserDefaults(suiteName: "cobaltkit.tests.\(UUID().uuidString)")!, keychain: .memory())
        try settings.setAPIKey(pasted: Self.key)
        var caps = Capabilities.unknown
        caps.kind = .fork
        caps.telemetry = true
        let t = FakeTelemetryTransport()
        let service = TelemetryService(
            runtime: rt, settings: settings, capabilities: { caps }, makeTransport: { _, _ in t }, app: Self.info, install: { "i" })

        service.becameActive()
        #expect(UncleanExit.leftover(in: rt.directory) != nil)              // running
        for _ in 0..<200 where t.calls == 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(t.calls >= 1)                                               // becoming active uploaded
        service.terminating()
        #expect(UncleanExit.leftover(in: rt.directory) == nil)              // a clean end
    }

    /// The owner's phone sent nothing after build 1.4 although 1.5 to 1.7 were installed over it: only the app
    /// uploads (the share sheet just writes), and only on becoming active, going to the background, a server
    /// refresh or a crash record. A new build over an existing install must pick up where the old one stopped.
    @MainActor
    @Test func aNewBuildOverAnExistingInstallUploadsOnlyWhatIsNewOnceTheServerIsKnown() async throws {
        let dir = try makeTempDirectory()
        let settings = Settings(defaults: UserDefaults(suiteName: "cobaltkit.tests.\(UUID().uuidString)")!, keychain: .memory())
        try settings.setAPIKey(pasted: Self.key)
        var fork = Capabilities.unknown
        fork.kind = .fork
        fork.telemetry = true

        // build 1.4: logs five lines and uploads them
        let old = TelemetryRuntime(directory: dir, process: .app, mirrorToOSLog: false)
        for i in 0..<5 { old.log.log(.info, .pipeline, "from 1.4 #\(i)") }
        old.log.flush()
        let oldTransport = FakeTelemetryTransport()
        let oldService = TelemetryService(
            runtime: old, settings: settings, capabilities: { fork }, makeTransport: { _, _ in oldTransport }, app: Self.info, install: { "i" })
        #expect(await oldService.sendNow().outcome == .done)

        // the owner then uses the share sheet (the extension writes lines the app never uploads)
        let share = TelemetryRuntime(directory: dir, process: .share, mirrorToOSLog: false)
        share.log.log(.info, .pipeline, "from the share sheet")
        share.log.flush()

        // build 1.7 launches over the same folder. The server's capabilities are not known yet (a cold start):
        // becoming active must not send, and must not wedge anything either
        let fresh = TelemetryRuntime(directory: dir, process: .app, mirrorToOSLog: false)
        fresh.log.log(.info, .app, "launch 1.7")
        fresh.log.flush()
        let caps = LockedBox(Capabilities.unknown)
        let transport = FakeTelemetryTransport()
        let service = TelemetryService(
            runtime: fresh, settings: settings, capabilities: { caps.withLock { $0 } }, makeTransport: { _, _ in transport },
            app: Self.info, install: { "i" })
        service.becameActive()
        try await Task.sleep(for: .milliseconds(150))
        #expect(transport.calls == 0)
        #expect(await service.pendingCounts().events >= 2)                    // still waiting, not lost

        // the server check lands (`AppModel.refreshServer` applies the capabilities, then asks for an upload)
        caps.withLock { $0 = fork }
        service.uploadSoon()
        for _ in 0..<200 {
            if transport.calls >= 1, await service.pendingCounts().events == 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(transport.calls >= 1)
        let text = transport.bodies.map { String(decoding: $0, as: UTF8.self) }.joined()
        #expect(text.contains("launch 1.7"))
        #expect(text.contains("from the share sheet"))                          // the extension's lines go out too
        #expect(!text.contains("from 1.4"))                                     // what 1.4 sent is not sent again
        #expect(await service.pendingCounts().events == 0)
    }

    // MARK: privacy

    @Test func theKeyNeverLeavesInAPayloadEvenWhenSomethingLoggedIt() async throws {
        let rt = try runtime()
        rt.log.log(.error, .net, "request failed with key \(Self.key)", data: ["header": .string("Api-Key \(Self.key)"), "apiKey": .string(Self.key)])
        rt.log.flush()
        let payloadWithKey = Data(#"{"diagnosticMetaData":{"terminationReason":"\#(Self.key)"}}"#.utf8)
        DiagnosticIngest.ingest(payloadWithKey, kind: .crash, at: TelemetryLog.nowMillis(), into: rt.crashes, log: rt.log)
        let t = FakeTelemetryTransport()
        let result = await uploader(rt, gate: allowed(t)).upload()
        #expect(result.outcome == .done)
        #expect(t.calls >= 2)
        for body in t.bodies { #expect(body.range(of: Data(Self.key.utf8)) == nil) }
        // the line is still there, with the secret blotted out
        let text = t.bodies.map { String(decoding: $0, as: UTF8.self) }.joined()
        #expect(text.contains("request failed with key [redacted]"))
    }

    // MARK: the real transport

    @Test func theHTTPTransportPostsJSONWithTheApiKeyHeader() async throws {
        let server = try await LoopbackServer.start { _ in .json(#"{"status":"success","accepted":{"events":1,"crashes":0}}"#, status: 202) }
        defer { server.stop() }
        let transport = HTTPTelemetryTransport(baseURL: server.base, apiKey: Self.key)
        let response = try await transport.send(Data(#"{"app":{},"events":[],"crashes":[]}"#.utf8))
        #expect(response.status == 202)
        let request = try #require(server.requests.first)
        #expect(request.method == "POST")
        #expect(request.path == "/telemetry")
        #expect(request.headers["authorization"] == "Api-Key \(Self.key)")
        #expect(request.headers["content-type"] == "application/json")
        #expect(String(decoding: request.body, as: UTF8.self) == #"{"app":{},"events":[],"crashes":[]}"#)
    }

    @Test func theHTTPTransportReadsTheErrorCodeAndRetryAfter() async throws {
        let server = try await LoopbackServer.start { _ in
            LoopbackServer.Response(status: 429, headers: ["content-type": "application/json", "retry-after": "120"],
                                    body: Data(#"{"status":"error","error":{"code":"error.telemetry.rate_limited"}}"#.utf8))
        }
        defer { server.stop() }
        let response = try await HTTPTelemetryTransport(baseURL: server.base, apiKey: Self.key).send(Data("{}".utf8))
        #expect(response.status == 429)
        #expect(response.errorCode == "error.telemetry.rate_limited")
        #expect(response.retryAfter == 120)
    }

    @Test func theCapabilityIsReadFromTheFeatures() {
        func caps(_ features: String) -> Capabilities? {
            HTTPCobaltClient.parseForkCapabilities(Data(#"{"server":"cobalt-cloudflare","features":{\#(features)}}"#.utf8))
        }
        #expect(caps(#""telemetry":true"#)?.telemetry == true)
        #expect(caps(#""telemetry":false"#)?.telemetry == false)
        #expect(caps(#""studio":true"#)?.telemetry == false)                // an older deploy: absent means no
        #expect(Capabilities.unknown.telemetry == false)
    }

    // MARK: session attribution & headers (Telemetry #2)

    @Test func theHTTPTransportAlwaysAttachesClientAndInstallAndRespectsResolvedSessionID() async throws {
        let server = try await LoopbackServer.start { _ in
            .json(#"{"status":"success","accepted":{"events":1,"crashes":0}}"#, status: 202)
        }
        defer { server.stop() }

        let liveSession = "11111111-1111-4111-8111-111111111111"
        let crashSession = "22222222-2222-4222-8222-222222222222"
        let installID = "33333333-3333-4333-8333-333333333333"
        let transport = HTTPTelemetryTransport(
            baseURL: server.base,
            apiKey: Self.key,
            headers: {
                [
                    (AnalyticsContext.clientHeader, "ios"),
                    (AnalyticsContext.installHeader, installID),
                    (AnalyticsContext.sessionHeader, liveSession),
                ]
            }
        )

        // 1. Explicit nil session omits `x-capy-session` even when live headers include one (MetricKit).
        _ = try await transport.send(Data("{}".utf8), sessionID: nil)
        // 2. Explicit crash session overrides live session.
        _ = try await transport.send(Data("{}".utf8), sessionID: crashSession)
        // 3. Default 1-arg send uses live session from headers.
        _ = try await transport.send(Data("{}".utf8))

        #expect(server.requests.count == 3)
        for req in server.requests {
            #expect(req.headers[AnalyticsContext.clientHeader] == "ios")
            #expect(req.headers[AnalyticsContext.installHeader] == installID)
        }
        #expect(server.requests[0].headers[AnalyticsContext.sessionHeader] == nil)
        #expect(server.requests[1].headers[AnalyticsContext.sessionHeader] == crashSession)
        #expect(server.requests[2].headers[AnalyticsContext.sessionHeader] == liveSession)
    }

    @Test func uploaderRoutesLiveSessionForCurrentRunCrashSessionForUncleanExitAndNilForMetricKit() async throws {
        final class SessionRecordingTransport: TelemetryTransport, Sendable {
            private let sent = Mutex<[(body: Data, sessionID: String?)]>([])
            var recorded: [(body: Data, sessionID: String?)] { sent.withLock { $0 } }

            func send(_ body: Data) async throws -> TelemetryHTTPResponse {
                try await send(body, sessionID: nil)
            }

            func send(_ body: Data, sessionID: String?) async throws -> TelemetryHTTPResponse {
                sent.withLock { $0.append((body, sessionID)) }
                return TelemetryHTTPResponse(status: 202)
            }
        }

        let dir = try makeTempDirectory()
        let oldSession = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
        let liveSession = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"

        // Simulate a prior run leaving behind a RunMarker with its persisted sessionID.
        let priorMarker = RunMarker(
            run: "oldrun",
            startedAt: 1_700_000_000_000,
            version: "1.2",
            build: "3",
            os: "iOS 27.0",
            sessionID: oldSession
        )
        UncleanExit.write(priorMarker, in: dir)

        // New launch collects the unclean exit into CrashStore (preserving oldSession),
        // also logs a same-run event, and uploads them in separate batches.
        let rt = TelemetryRuntime(directory: dir, process: .app, mirrorToOSLog: false)
        let unclean = try #require(rt.collectUncleanExit())
        #expect(unclean.sessionID == oldSession)

        rt.log.log(.info, .app, "fresh launch event")
        rt.log.flush()

        let transport = SessionRecordingTransport()
        let up = TelemetryUploader(
            log: rt.log,
            crashes: rt.crashes,
            stateURL: rt.uploadStateURL,
            app: { Self.info },
            install: { "install-uuid" },
            gate: { .allowed(transport: transport, secrets: [Self.key]) },
            sessionID: { liveSession }
        )
        let firstResult = await up.upload()
        #expect(firstResult.outcome == .done)
        #expect(firstResult.crashes == 1)
        #expect(firstResult.events >= 1)

        // Batch 0: unclean_exit crash -> oldSession; Batch 1: current-run events -> liveSession.
        #expect(transport.recorded.count == 2)
        #expect(transport.recorded[0].sessionID == oldSession)
        #expect(transport.recorded[1].sessionID == liveSession)

        // Now ingest a MetricKit diagnostic (sessionID == nil) and verify it uploads with sessionID == nil.
        let mkPayload = Data(#"{"diagnosticMetaData":{"signal":"11"}}"#.utf8)
        DiagnosticIngest.ingest(mkPayload, kind: .crash, at: 1_700_000_005_000, into: rt.crashes, log: nil)
        let secondResult = await up.upload()
        #expect(secondResult.outcome == .done)
        #expect(secondResult.crashes == 1)
        #expect(transport.recorded.count == 3)
        #expect(transport.recorded[2].sessionID == nil)

        // Legacy RunMarker & CrashRecord JSON without `sessionID` still decodes cleanly.
        let legacyMarkerJSON = Data(#"{"run":"r1","startedAt":1,"version":"1.0","build":"1","os":"iOS 26"}"#.utf8)
        let decodedMarker = try JSONDecoder().decode(RunMarker.self, from: legacyMarkerJSON)
        #expect(decodedMarker.sessionID == nil)
    }
}
