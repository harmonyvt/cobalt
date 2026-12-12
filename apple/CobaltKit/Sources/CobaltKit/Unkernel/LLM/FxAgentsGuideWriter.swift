import CryptoKit
import Foundation

/// Off-main helper that seeds and safely upgrades stock `/mnt/io/AGENTS.md` inside the Unkernel
/// workspace without ever overwriting user customizations or downgrading newer managed versions.
///
/// Mirrors the exact checksum + marker-version logic in `deploy/unkernel/fx-config/fx-init-home`
/// so users receive updated guidance immediately upon app update even before re-downloading a new
/// `.erofs` rootfs image.
public enum FxAgentsGuideWriter: Sendable {
    public enum SyncResult: Sendable, Equatable {
        case created
        case upgraded
        case upToDate
        case preservedUserModified
        case skippedNewerVersion
    }

    public static let currentVersion = 2

    /// Historical stock `AGENTS.md` SHA-256 digests shipped before `.agents-managed-sha256` existed
    /// (with and without trailing newline).
    public static let legacyStockSHA256s: Set<String> = [
        "71b55d549a3fa3032c865a1b3b779af020beb3ae3ea83b804cc2c07671f2fc38",
        "685130245bf8cf37959bbb718015a45fb7bd32504a185c473a48cb3828132956",
    ]

    /// Canonical managed workspace `AGENTS.md` (kept byte-identical to `deploy/unkernel/fx-config/AGENTS.md`).
    public static let defaultContent = """
    # Capystore Unkernel Agent Guide (`fx`)

    You are running inside an on-device ARM64 Alpine Linux VM (Unkernel) hosted by Capystore.

    ## Workspace & Storage Rules (IMPORTANT)
    - **`/mnt/io`** is the persistent host-mounted workspace (9P). Save all final downloads, processed media, and large scratch files under `/mnt/io/` (and use `/mnt/io/.tmp` for temporary files; `TMPDIR=/mnt/io/.tmp` is set in login shells).
    - **NEVER stage large media files in `/tmp` or `/root`**: those live in guest RAM (256–512 MiB cap) and will OOM-kill the VM.
    - **`/mnt/library`** (when mounted) is a read-only view of the user's offline Capystore library files. Never attempt to write into `/mnt/library`.
    - Persistent `fx` state (settings, provider auth, sessions, skills) lives in `/mnt/io/.fx` (symlinked at `/root/.fx`).

    ## Web Fetching & File Writing (IMPORTANT)
    - **Avoid the built-in `web_fetch` tool for modern websites**: `fx` v0.0.20's built-in `web_fetch` fails with `unsupported content encoding` on Brotli (`br`) and `zstd` responses (Cloudflare, Britannica, National Geographic, etc.). Never retry a failing `web_fetch` call.
    - **Fetch web pages and APIs via `shell`**:
      - Prefer `web-fetch "<url>"` (supports `gzip`, `br`, and `zstd` via `curl --compressed`, enforces timeouts and byte caps, and extracts clean readable text from HTML; supports `--max-chars N` and `--raw`).
      - If `web-fetch` is not installed yet (older rootfs image), use `curl -fsSL --compressed --max-time 20 "<url>"` directly (and pipe HTML through `python3` or `head` to keep output concise).
    - **Creating new files**: When asked to create or save a file, write directly to `/mnt/io/<filename>` with the `write` tool (or `shell` redirection). Never call `read` on a file you have not created yet.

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

    ## Baked-In CLI Tools (both profiles)
    - **`web-fetch`**: `curl --compressed` + readable HTML text extractor (`web-fetch "https://example.com"`).
    - **`yt-dlp`**: preconfigured in `/etc/yt-dlp/config` with `--no-js-runtimes --js-runtimes quickjs` (QuickJS `qjs` is installed for YouTube/JS extraction). Always pass `-P /mnt/io --paths temp:/mnt/io/.tmp`.
    - **`ffmpeg` & `ffprobe`**: prefer stream copy (`-c copy` / `-c:v copy`) whenever re-encoding is unnecessary — CPU runs under WASM JIT, so remuxing/trimming/audio-only processing is fast while heavy video re-encodes are slower.
    - **`img2webp`**: assemble animated WebP images/stickers from frame sequences.
    - Also available: `bash`, `curl`, `jq`, `file`, `unzip`, `xz`, `python3`, `qjs`.

    ## Skills
    See `~/.fx/skills/cobalt-media/SKILL.md` for copy-ready media download, lossless trim, EBU R128 `-14 LUFS` loudness leveling, and animated WebP recipes.

    <!-- cobalt-unkernel-agents:v2 -->

    """

    /// Resolves `<workspaceRoot>/AGENTS.md` (mounted at `/mnt/io/AGENTS.md` inside Linux).
    public static func agentsFileURL(workspaceRoot: URL) -> URL {
        workspaceRoot.appendingPathComponent("AGENTS.md", isDirectory: false)
    }

    /// Resolves `<workspaceRoot>/.fx/.agents-managed-sha256`.
    public static func managedChecksumFileURL(workspaceRoot: URL) -> URL {
        workspaceRoot
            .appendingPathComponent(".fx", isDirectory: true)
            .appendingPathComponent(".agents-managed-sha256", isDirectory: false)
    }

    /// Computes lowercase hex SHA-256 digest for `data`.
    public static func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Extracts integer version `N` from `<!-- cobalt-unkernel-agents:vN -->` (returns `0` if absent).
    public static func markerVersion(in text: String) -> Int {
        let prefix = "<!-- cobalt-unkernel-agents:v"
        let suffix = " -->"
        var highest = 0
        var searchStart = text.startIndex
        while let prefixRange = text.range(of: prefix, range: searchStart..<text.endIndex) {
            let digitsStart = prefixRange.upperBound
            guard let suffixRange = text.range(of: suffix, range: digitsStart..<text.endIndex) else {
                break
            }
            let numStr = String(text[digitsStart..<suffixRange.lowerBound])
            if let value = Int(numStr), value > highest {
                highest = value
            }
            searchStart = suffixRange.upperBound
        }
        return highest
    }

    /// Seeds or safely upgrades `<workspaceRoot>/AGENTS.md` off-main.
    ///
    /// - Creates `AGENTS.md` if absent.
    /// - Upgrades `AGENTS.md` only when its existing bytes match either the recorded managed SHA-256
    ///   (`.fx/.agents-managed-sha256`) or a known historical stock SHA-256, and never downgrades a
    ///   higher `<!-- cobalt-unkernel-agents:vN -->` version.
    /// - Leaves any user-customized `AGENTS.md` completely untouched.
    @discardableResult
    public static func syncIfManaged(
        workspaceRoot: URL,
        content: String = defaultContent
    ) throws -> SyncResult {
        MainThreadGuard.assertOffMain()

        let fm = FileManager.default
        let agentsURL = agentsFileURL(workspaceRoot: workspaceRoot)
        let checksumURL = managedChecksumFileURL(workspaceRoot: workspaceRoot)
        let fxDirURL = checksumURL.deletingLastPathComponent()

        let targetData = Data(content.utf8)
        let targetSHA = sha256Hex(targetData)

        if !fm.fileExists(atPath: agentsURL.path) {
            try fm.createDirectory(at: fxDirURL, withIntermediateDirectories: true)
            try targetData.write(to: agentsURL, options: [.atomic])
            try Data("\(targetSHA)\n".utf8).write(to: checksumURL, options: [.atomic])
            return .created
        }

        let existingData = try Data(contentsOf: agentsURL)
        let existingSHA = sha256Hex(existingData)

        if existingSHA == targetSHA {
            if !fm.fileExists(atPath: fxDirURL.path) {
                try? fm.createDirectory(at: fxDirURL, withIntermediateDirectories: true)
            }
            let recorded = (try? String(contentsOf: checksumURL, encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if recorded != targetSHA {
                try? Data("\(targetSHA)\n".utf8).write(to: checksumURL, options: [.atomic])
            }
            return .upToDate
        }

        let targetVer = markerVersion(in: content)
        let existingText = String(decoding: existingData, as: UTF8.self)
        let existingVer = markerVersion(in: existingText)
        if existingVer > targetVer {
            return .skippedNewerVersion
        }

        let recordedSHA = (try? String(contentsOf: checksumURL, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        let isStockUnmodified = (recordedSHA != nil && recordedSHA == existingSHA)
            || legacyStockSHA256s.contains(existingSHA)

        guard isStockUnmodified else {
            return .preservedUserModified
        }

        try fm.createDirectory(at: fxDirURL, withIntermediateDirectories: true)
        try targetData.write(to: agentsURL, options: [.atomic])
        try Data("\(targetSHA)\n".utf8).write(to: checksumURL, options: [.atomic])
        return .upgraded
    }
}
