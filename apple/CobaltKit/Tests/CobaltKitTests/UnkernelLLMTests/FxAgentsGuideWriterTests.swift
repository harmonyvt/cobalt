import Foundation
import Testing
@testable import CobaltKit

@Suite("UnkernelLLM FxAgentsGuideWriter & WebFetch Helper Tests")
struct FxAgentsGuideWriterTests {
    private static let legacyV1AgentsContent = """
    # Capystore Unkernel Agent Guide (`fx`)

    You are running inside an on-device ARM64 Alpine Linux VM (Unkernel) hosted by Capystore.

    ## Workspace & Storage Rules (IMPORTANT)
    - **`/mnt/io`** is the persistent host-mounted workspace (9P). Save all final downloads, processed media, and large scratch files under `/mnt/io/` (and use `/mnt/io/.tmp` for temporary files; `TMPDIR=/mnt/io/.tmp` is set in login shells).
    - **NEVER stage large media files in `/tmp` or `/root`**: those live in guest RAM (256–512 MiB cap) and will OOM-kill the VM.
    - **`/mnt/library`** (when mounted) is a read-only view of the user's offline Capystore library files. Never attempt to write into `/mnt/library`.
    - Persistent `fx` state (settings, provider auth, sessions, skills) lives in `/mnt/io/.fx` (symlinked at `/root/.fx`).

    ## Local Media Services (`alpine-cobalt` full profile)
    Manage the local services with `cobalt-svc`:
    - `cobalt-svc start cobalt` | `cobalt-svc start helper` | `cobalt-svc start ytdlp` | `cobalt-svc start all`
    - `cobalt-svc status all` / `cobalt-svc stop all`

    Endpoints (loopback inside the VM):
    - **Cobalt API (`http://127.0.0.1:9000/`)**:
      - Health / info: `curl -fsS http://127.0.0.1:9000/`
      - Resolve a media URL:
        ```sh
        curl -fsS -X POST http://127.0.0.1:9000/ \\
          -H 'Accept: application/json' \\
          -H 'Content-Type: application/json' \\
          -d '{"url":"https://example.com/video"}'
        ```
      - Returns JSON with `status` (`tunnel`, `redirect`, `picker`, or `error`). Download the returned `url` directly into `/mnt/io/` with `curl -fsSL -o /mnt/io/<file> "<url>"`.
    - **Helper (`http://127.0.0.1:9100/`)** and **yt-dlp HTTP server (`http://127.0.0.1:9300/health`)**: available when started via `cobalt-svc`.

    On the lean `alpine-workbench` profile, `cobalt-svc` and Node are not installed — use `yt-dlp`, `ffmpeg`, `ffprobe`, and `img2webp` directly.

    ## Baked-In CLI Media Tools (both profiles)
    - **`yt-dlp`**: preconfigured in `/etc/yt-dlp/config` with `--no-js-runtimes --js-runtimes quickjs` (QuickJS `qjs` is installed for YouTube/JS extraction). Always pass `-P /mnt/io --paths temp:/mnt/io/.tmp`.
    - **`ffmpeg` & `ffprobe`**: prefer stream copy (`-c copy` / `-c:v copy`) whenever re-encoding is unnecessary — CPU runs under WASM JIT, so remuxing/trimming/audio-only processing is fast while heavy video re-encodes are slower.
    - **`img2webp`**: assemble animated WebP images/stickers from frame sequences.
    - Also available: `bash`, `curl`, `jq`, `file`, `unzip`, `xz`, `python3`, `qjs`.

    ## Skills
    See `~/.fx/skills/cobalt-media/SKILL.md` for copy-ready media download, lossless trim, EBU R128 `-14 LUFS` loudness leveling, and animated WebP recipes.
    """

    private func makeTempWorkspace() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fx-agents-guide-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func repoRootURL() -> URL {
        // .../apple/CobaltKit/Tests/CobaltKitTests/UnkernelLLMTests/FxAgentsGuideWriterTests.swift -> 6 parents up
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 {
            url.deleteLastPathComponent()
        }
        return url
    }

    @Test func createsGuideFromScratchAndIsIdempotent() throws {
        let workspace = try makeTempWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace) }

        let first = try FxAgentsGuideWriter.syncIfManaged(workspaceRoot: workspace)
        #expect(first == .created)

        let agentsURL = FxAgentsGuideWriter.agentsFileURL(workspaceRoot: workspace)
        let checksumURL = FxAgentsGuideWriter.managedChecksumFileURL(workspaceRoot: workspace)
        let written = try String(contentsOf: agentsURL, encoding: .utf8)
        #expect(written == FxAgentsGuideWriter.defaultContent)
        #expect(written.contains("web-fetch"))
        #expect(written.contains("curl -fsSL --compressed"))
        #expect(FxAgentsGuideWriter.markerVersion(in: written) == FxAgentsGuideWriter.currentVersion)

        let recordedSHA = try String(contentsOf: checksumURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(recordedSHA == FxAgentsGuideWriter.sha256Hex(Data(written.utf8)))

        let second = try FxAgentsGuideWriter.syncIfManaged(workspaceRoot: workspace)
        #expect(second == .upToDate)
    }

    @Test func upgradesLegacyV1StockAgentsGuideSafely() throws {
        for suffix in ["", "\n"] {
            let workspace = try makeTempWorkspace()
            defer { try? FileManager.default.removeItem(at: workspace) }

            let legacyText = Self.legacyV1AgentsContent + suffix
            let legacyData = Data(legacyText.utf8)
            #expect(FxAgentsGuideWriter.legacyStockSHA256s.contains(FxAgentsGuideWriter.sha256Hex(legacyData)))

            let agentsURL = FxAgentsGuideWriter.agentsFileURL(workspaceRoot: workspace)
            try legacyData.write(to: agentsURL, options: [.atomic])

            let result = try FxAgentsGuideWriter.syncIfManaged(workspaceRoot: workspace)
            #expect(result == .upgraded)

            let updated = try String(contentsOf: agentsURL, encoding: .utf8)
            #expect(updated == FxAgentsGuideWriter.defaultContent)
            #expect(updated.contains("<!-- cobalt-unkernel-agents:v2 -->"))
        }
    }

    @Test func upgradesUnmodifiedManagedGuideAndNeverClobbersUserEditsOrNewerVersions() throws {
        let workspace = try makeTempWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace) }

        // 1. Seed v2
        #expect(try FxAgentsGuideWriter.syncIfManaged(workspaceRoot: workspace) == .created)

        // 2. Upgrade unmodified v2 -> v3
        let v3Content = FxAgentsGuideWriter.defaultContent
            .replacingOccurrences(of: "<!-- cobalt-unkernel-agents:v2 -->", with: "<!-- cobalt-unkernel-agents:v3 -->")
        #expect(try FxAgentsGuideWriter.syncIfManaged(workspaceRoot: workspace, content: v3Content) == .upgraded)

        // 3. Running older v2 sync against v3 refuses to downgrade
        #expect(try FxAgentsGuideWriter.syncIfManaged(workspaceRoot: workspace, content: FxAgentsGuideWriter.defaultContent) == .skippedNewerVersion)
        let agentsURL = FxAgentsGuideWriter.agentsFileURL(workspaceRoot: workspace)
        #expect(try String(contentsOf: agentsURL, encoding: .utf8) == v3Content)

        // 4. User customizes AGENTS.md -> future v4 upgrade MUST preserve user edits untouched
        let customContent = v3Content + "\n## My Custom Project Notes\nKeep these notes.\n"
        try Data(customContent.utf8).write(to: agentsURL, options: [.atomic])

        let v4Content = FxAgentsGuideWriter.defaultContent
            .replacingOccurrences(of: "<!-- cobalt-unkernel-agents:v2 -->", with: "<!-- cobalt-unkernel-agents:v4 -->")
        #expect(try FxAgentsGuideWriter.syncIfManaged(workspaceRoot: workspace, content: v4Content) == .preservedUserModified)
        #expect(try String(contentsOf: agentsURL, encoding: .utf8) == customContent)
    }

    @Test func engineSyncFxSettingsAndOpenACPSeedAndUpgradeAgentsGuide() async throws {
        let base = try makeTempWorkspace()
        let ioDir = base.appendingPathComponent("io", isDirectory: true)
        let libDir = base.appendingPathComponent("library", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let bridge = try UnkernelNinePBridge(ioRootURL: ioDir, libraryRootURL: libDir)
        let runtime = PreviewUnkernelRuntime()
        let engine = UnkernelEngine(runtime: runtime, nineP: bridge, autoRegisterLifecycle: false)

        // Pre-seed legacy v1 AGENTS.md in /mnt/io
        let agentsURL = FxAgentsGuideWriter.agentsFileURL(workspaceRoot: ioDir)
        try Data(Self.legacyV1AgentsContent.utf8).write(to: agentsURL, options: [.atomic])

        try await engine.syncFxSettings(
            preset: .appleLocal,
            appleStatus: UnkernelAppleModelStatus(
                available: true,
                variantName: "AFM 3 Core Advanced",
                contextSize: 8192,
                supportsToolCalling: true,
                supportsVision: true
            ),
            lanModelName: "qwen3-coder:30b"
        )
        let afterSync = try String(contentsOf: agentsURL, encoding: .utf8)
        #expect(afterSync == FxAgentsGuideWriter.defaultContent)

        // Removing AGENTS.md and calling openACP also re-seeds it before spawning fx acp
        try FileManager.default.removeItem(at: agentsURL)
        _ = try await engine.boot()
        let session = try await engine.openACP()
        defer { Task { try? await engine.closeACP(sessionId: session.sessionId) } }

        let afterACP = try String(contentsOf: agentsURL, encoding: .utf8)
        #expect(afterACP == FxAgentsGuideWriter.defaultContent)
    }

    #if os(macOS)
    @Test func defaultContentMatchesDeployAgentsMdByteForByte() throws {
        let deployAgentsURL = Self.repoRootURL()
            .appendingPathComponent("deploy/unkernel/fx-config/AGENTS.md")
        guard FileManager.default.fileExists(atPath: deployAgentsURL.path) else { return }

        let repoBytes = try Data(contentsOf: deployAgentsURL)
        let swiftBytes = Data(FxAgentsGuideWriter.defaultContent.utf8)
        #expect(repoBytes == swiftBytes)
    }

    @Test func webFetchScriptHandlesGzipHTMLRawTruncationBinaryAndDisallowedSchemes() throws {
        let scriptURL = Self.repoRootURL()
            .appendingPathComponent("deploy/unkernel/bin/web-fetch")
        guard FileManager.default.fileExists(atPath: scriptURL.path) else { return }

        let pyDriver = """
        import gzip, http.server, json, subprocess, sys, threading

        script = sys.argv[1]

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, fmt, *args):
                pass
            def do_GET(self):
                if self.path == "/capybara":
                    html = (
                        "<!doctype html><html><head><title>Capybara Facts</title>"
                        "<style>body{color:red}</style>"
                        "<script>console.log('ignored-script-payload')</script></head>"
                        "<body><h1>Capybara</h1>"
                        "<p>The capybara is the world's largest living rodent.</p>"
                        "<ul><li>Native to South America</li><li>Semi-aquatic herbivore</li></ul>"
                        "<svg><text>ignored-svg</text></svg>"
                        "</body></html>"
                    ).encode("utf-8")
                    accept_enc = self.headers.get("Accept-Encoding", "")
                    if "gzip" in accept_enc:
                        payload = gzip.compress(html)
                        self.send_response(200)
                        self.send_header("Content-Type", "text/html; charset=utf-8")
                        self.send_header("Content-Encoding", "gzip")
                        self.send_header("Content-Length", str(len(payload)))
                        self.end_headers()
                        self.wfile.write(payload)
                    else:
                        self.send_response(500)
                        self.end_headers()
                elif self.path == "/large":
                    payload = ("fact line 0123456789\\n" * 400).encode("utf-8")
                    self.send_response(200)
                    self.send_header("Content-Type", "text/plain; charset=utf-8")
                    self.send_header("Content-Length", str(len(payload)))
                    self.end_headers()
                    self.wfile.write(payload)
                elif self.path == "/binary":
                    payload = b"\\x89PNG\\r\\n\\x1a\\n" + b"\\x00" * 64
                    self.send_response(200)
                    self.send_header("Content-Type", "image/png")
                    self.send_header("Content-Length", str(len(payload)))
                    self.end_headers()
                    self.wfile.write(payload)
                else:
                    self.send_response(404)
                    self.send_header("Content-Type", "text/plain")
                    self.end_headers()
                    self.wfile.write(b"not found")

        srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        port = srv.server_address[1]
        t = threading.Thread(target=srv.serve_forever, daemon=True)
        t.start()

        try:
            # 1. Gzip HTML -> readable text extraction
            r1 = subprocess.run([sys.executable, script, f"http://127.0.0.1:{port}/capybara"], capture_output=True, text=True)
            assert r1.returncode == 0, r1.stderr
            assert "Title: Capybara Facts" in r1.stdout, r1.stdout
            assert "largest living rodent" in r1.stdout, r1.stdout
            assert "- Native to South America" in r1.stdout, r1.stdout
            assert "ignored-script-payload" not in r1.stdout, r1.stdout
            assert "ignored-svg" not in r1.stdout, r1.stdout

            # 2. Raw mode returns raw HTML
            r2 = subprocess.run([sys.executable, script, "--raw", f"http://127.0.0.1:{port}/capybara"], capture_output=True, text=True)
            assert r2.returncode == 0, r2.stderr
            assert "<h1>Capybara</h1>" in r2.stdout, r2.stdout

            # 3. Byte & char caps truncate cleanly without failing
            r3 = subprocess.run([sys.executable, script, "--max-bytes", "1500", "--max-chars", "300", f"http://127.0.0.1:{port}/large"], capture_output=True, text=True)
            assert r3.returncode == 0, r3.stderr
            assert "truncated at" in r3.stdout, r3.stdout
            assert "response body capped at 1500 bytes" in r3.stdout, r3.stdout

            # 4. Binary response fails with curl download hint
            r4 = subprocess.run([sys.executable, script, f"http://127.0.0.1:{port}/binary"], capture_output=True, text=True)
            assert r4.returncode == 1, r4.stdout
            assert "binary content (image/png" in r4.stderr, r4.stderr
            assert "/mnt/io/" in r4.stderr, r4.stderr

            # 5. HTTP 404 returns error status
            r5 = subprocess.run([sys.executable, script, f"http://127.0.0.1:{port}/missing"], capture_output=True, text=True)
            assert r5.returncode == 1
            assert "HTTP 404" in r5.stderr, r5.stderr

            # 6. Disallowed scheme & blocked internal host rejected with exit 2
            r6 = subprocess.run([sys.executable, script, "file:///etc/passwd"], capture_output=True, text=True)
            assert r6.returncode == 2
            assert "unsupported URL scheme" in r6.stderr, r6.stderr

            r7 = subprocess.run([sys.executable, script, "http://cobalt-llm.internal/health"], capture_output=True, text=True)
            assert r7.returncode == 2
            assert "blocked internal host" in r7.stderr, r7.stderr
        finally:
            srv.shutdown()
        """

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        proc.arguments = ["-c", pyDriver, scriptURL.path]
        let stderrPipe = Pipe()
        proc.standardError = stderrPipe
        try proc.run()
        proc.waitUntilExit()

        let stderrText = String(data: stderrPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        #expect(proc.terminationStatus == 0, "web-fetch integration test failed: \(stderrText)")
    }

    @Test func fxInitHomeSyncAgentsMdUpgradesLegacyAndPreservesUserEdits() throws {
        let initScriptURL = Self.repoRootURL()
            .appendingPathComponent("deploy/unkernel/fx-config/fx-init-home")
        let deployAgentsURL = Self.repoRootURL()
            .appendingPathComponent("deploy/unkernel/fx-config/AGENTS.md")
        guard FileManager.default.fileExists(atPath: initScriptURL.path),
              FileManager.default.fileExists(atPath: deployAgentsURL.path)
        else { return }

        let sandbox = try makeTempWorkspace()
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let etcFx = sandbox.appendingPathComponent("etc_fx", isDirectory: true)
        let mntIo = sandbox.appendingPathComponent("mnt_io", isDirectory: true)
        try FileManager.default.createDirectory(at: etcFx, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: mntIo.appendingPathComponent(".fx", isDirectory: true),
            withIntermediateDirectories: true
        )
        try FileManager.default.copyItem(at: deployAgentsURL, to: etcFx.appendingPathComponent("AGENTS.md"))

        // Extract helper definitions up through sync_agents_md and run all 4 scenarios under /bin/sh
        let rawScript = try String(contentsOf: initScriptURL, encoding: .utf8)
        let cutoffRange = try #require(rawScript.range(of: "\nseed_skills()"))
        let helperSection = String(rawScript[..<cutoffRange.lowerBound])

        let driver = """
        \(helperSection)
        ETC_FX="$1"
        MNT_IO="$2"
        AGENTS_MANAGED_SHA_FILE="$MNT_IO/.fx/.agents-managed-sha256"

        # 1. Fresh seed
        sync_agents_md
        cmp -s "$ETC_FX/AGENTS.md" "$MNT_IO/AGENTS.md" || { echo "fresh seed failed" >&2; exit 10; }
        test -s "$AGENTS_MANAGED_SHA_FILE" || { echo "missing checksum file" >&2; exit 11; }

        # 2. Legacy v1 stock file (no checksum file) -> upgraded
        rm -f "$AGENTS_MANAGED_SHA_FILE"
        cp "$3" "$MNT_IO/AGENTS.md"
        sync_agents_md
        cmp -s "$ETC_FX/AGENTS.md" "$MNT_IO/AGENTS.md" || { echo "legacy v1 upgrade failed" >&2; exit 12; }

        # 3. Higher version (v3) -> never downgraded by v2
        sed 's/cobalt-unkernel-agents:v2/cobalt-unkernel-agents:v3/' "$ETC_FX/AGENTS.md" > "$MNT_IO/AGENTS.md"
        file_sha256 "$MNT_IO/AGENTS.md" > "$AGENTS_MANAGED_SHA_FILE"
        sync_agents_md
        grep -q 'cobalt-unkernel-agents:v3' "$MNT_IO/AGENTS.md" || { echo "downgraded newer version" >&2; exit 13; }

        # 4. User-modified file -> never overwritten
        cp "$ETC_FX/AGENTS.md" "$MNT_IO/AGENTS.md"
        file_sha256 "$MNT_IO/AGENTS.md" > "$AGENTS_MANAGED_SHA_FILE"
        printf '\\nCustom user note\\n' >> "$MNT_IO/AGENTS.md"
        sync_agents_md
        grep -q 'Custom user note' "$MNT_IO/AGENTS.md" || { echo "clobbered user edit" >&2; exit 14; }
        """

        let legacyFile = sandbox.appendingPathComponent("legacy_v1.md")
        try Data(Self.legacyV1AgentsContent.utf8).write(to: legacyFile)
        let driverFile = sandbox.appendingPathComponent("test_sync.sh")
        try Data(driver.utf8).write(to: driverFile)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = [driverFile.path, etcFx.path, mntIo.path, legacyFile.path]
        let stderrPipe = Pipe()
        proc.standardError = stderrPipe
        try proc.run()
        proc.waitUntilExit()

        let stderrText = String(data: stderrPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        #expect(proc.terminationStatus == 0, "fx-init-home sync_agents_md test failed: \(stderrText)")
    }
    #endif
}
