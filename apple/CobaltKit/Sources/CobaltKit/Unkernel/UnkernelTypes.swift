import Foundation

// MARK: - Core Enums

/// Hardware / rootfs profile for the Unkernel Linux VM.
public enum UnkernelProfile: String, Sendable, Equatable, Codable, CaseIterable {
    case full
    case workbench

    /// Default EROFS image filename for this profile.
    public var defaultImageName: String {
        switch self {
        case .full: "alpine-cobalt.erofs"
        case .workbench: "alpine-workbench.erofs"
        }
    }

    /// Default guest RAM allocation in MiB.
    public var defaultMemoryCapMB: Int {
        switch self {
        case .full: 512
        case .workbench: 384
        }
    }
}

/// Lifecycle state of the on-device Linux VM.
public enum UnkernelVMState: String, Sendable, Equatable, Codable {
    case unsupported
    case imageMissing
    case cold
    case booting
    case warm
    case running
    case suspended
    case throttled
    case crashed

    /// True when the VM is actively running or warm and ready to execute commands.
    public var isReady: Bool {
        self == .running || self == .warm
    }
}

/// Honest execution origin for a Capture (`resolve` / `createStudio`) request.
public enum ComputeRouteOrigin: String, Sendable, Equatable, Codable {
    /// Executed locally inside the on-device Unkernel VM on the user's residential IP.
    case localResidential
    /// Attempted local execution (or local mode was enabled) but fell back to Cloudflare.
    case cloudFallback
    /// Routed directly to Cloudflare without attempting local execution.
    case cloudDirect
}

/// Telemetry receipt recording where and how a routed Capture request executed.
public struct ComputeRouteReceipt: Sendable, Equatable, Identifiable, Codable {
    public let id: UUID
    public let timestamp: Date
    public let origin: ComputeRouteOrigin
    public let service: String
    public let elapsedMs: Int
    public let fallbackReason: String?

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        origin: ComputeRouteOrigin,
        service: String,
        elapsedMs: Int,
        fallbackReason: String? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.origin = origin
        self.service = service
        self.elapsedMs = elapsedMs
        self.fallbackReason = fallbackReason
    }
}

/// Attribution tag for every command, PTY session, or guest request.
public enum UnkernelCaller: String, Sendable, Equatable, Codable {
    case user
    case localMCP = "mcp:local"
    case relayMCP = "mcp:relay"
    case chat
    case cobalt
    case ytdlp
    case helper

    /// True when initiated by an MCP client (local or relay) and subject to the MCP pause switch.
    public var isMCP: Bool {
        self == .localMCP || self == .relayMCP
    }
}

/// Host-to-guest 9P mount points.
public enum UnkernelMount: String, Sendable, Equatable, Codable, CaseIterable {
    /// Read-write workspace mounted at `/mnt/io` (backed by `AppGroup/Unkernel/workspace`).
    case io
    /// Read-only library media mounted at `/mnt/library` (backed by `OfflineStore` files directory).
    case library

    public var isReadOnly: Bool {
        self == .library
    }

    public var guestPath: String {
        switch self {
        case .io: "/mnt/io"
        case .library: "/mnt/library"
        }
    }
}

/// Signals that can be delivered to an interactive PTY session.
public enum UnkernelPTYSignal: String, Sendable, Equatable, Codable {
    case sigint = "SIGINT"
    case sigterm = "SIGTERM"
    case eof = "EOF"

    /// Default POSIX control byte representation when forwarded over PTY stdin.
    public var controlByte: UInt8? {
        switch self {
        case .sigint: 0x03 // ^C
        case .eof: 0x04    // ^D
        case .sigterm: nil
        }
    }
}

/// Named guest service identifier (supports string literals as well as built-in constants).
public struct UnkernelService: RawRepresentable, Hashable, Sendable, Equatable, Codable, ExpressibleByStringLiteral {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public init(stringLiteral value: String) {
        self.rawValue = value
    }

    public static let helper = UnkernelService(rawValue: "helper")
    public static let ytdlp = UnkernelService(rawValue: "ytdlp")
    public static let ffmpeg = UnkernelService(rawValue: "ffmpeg")
    public static let python = UnkernelService(rawValue: "python")
    public static let node = UnkernelService(rawValue: "node")
}

// MARK: - Telemetry & Status Models

/// WebKit / Unkernel Wasm JIT compilation & GC statistics.
public struct UnkernelJITStats: Sendable, Equatable, Codable {
    public var enabled: Bool
    public var compiled: Int
    public var live: Int
    public var maxLive: Int
    public var freed: Int
    public var collected: Int
    public var retained: Int
    public var gcNudges: Int
    public var failed: Int
    public var refused: Int

    public static let empty = UnkernelJITStats()

    public init(
        enabled: Bool = false,
        compiled: Int = 0,
        live: Int = 0,
        maxLive: Int = 0,
        freed: Int = 0,
        collected: Int = 0,
        retained: Int = 0,
        gcNudges: Int = 0,
        failed: Int = 0,
        refused: Int = 0
    ) {
        self.enabled = enabled
        self.compiled = compiled
        self.live = live
        self.maxLive = maxLive
        self.freed = freed
        self.collected = collected
        self.retained = retained
        self.gcNudges = gcNudges
        self.failed = failed
        self.refused = refused
    }
}

/// Status of guest-side services (e.g. HTTP helper, yt-dlp, ffmpeg).
public struct UnkernelServiceStatus: Sendable, Equatable, Codable {
    public var helperReady: Bool
    public var helperPort: UInt16?
    public var runningServices: [String]
    public var servicePorts: [String: UInt16]

    public static let empty = UnkernelServiceStatus()

    public init(
        helperReady: Bool = false,
        helperPort: UInt16? = nil,
        runningServices: [String] = [],
        servicePorts: [String: UInt16] = [:]
    ) {
        self.helperReady = helperReady
        self.helperPort = helperPort
        self.runningServices = runningServices
        self.servicePorts = servicePorts
    }

    public func isRunning(_ service: UnkernelService) -> Bool {
        if service == .helper && helperReady { return true }
        return runningServices.contains(service.rawValue)
    }

    public func port(for service: UnkernelService) -> UInt16? {
        if service == .helper, let helperPort { return helperPort }
        return servicePorts[service.rawValue]
    }
}

/// Metadata describing one interactive PTY session inside the VM.
public struct UnkernelPTYInfo: Sendable, Equatable, Identifiable, Codable {
    public let id: String
    public var name: String
    public var shell: String
    public var cwd: String
    public var cols: Int
    public var rows: Int
    public var origin: UnkernelCaller
    public var exited: Bool
    public var exitCode: Int32?

    public init(
        id: String,
        name: String,
        shell: String = "/bin/sh",
        cwd: String = "/mnt/io",
        cols: Int = 80,
        rows: Int = 24,
        origin: UnkernelCaller = .user,
        exited: Bool = false,
        exitCode: Int32? = nil
    ) {
        self.id = id
        self.name = name
        self.shell = shell
        self.cwd = cwd
        self.cols = cols
        self.rows = rows
        self.origin = origin
        self.exited = exited
        self.exitCode = exitCode
    }
}

/// Immutable, equality-gated VM state snapshot published by `UnkernelEngine` (ARCHITECTURE.md Rule 2).
public struct UnkernelSnapshot: Sendable, Equatable {
    public var isSupported: Bool
    public var state: UnkernelVMState
    public var profile: UnkernelProfile
    public var rootfsVersion: String?
    public var kernelVersion: String?
    public var cpus: Int
    public var ramMB: Int
    public var memoryCapMB: Int
    public var jetsamLimitMB: Int?
    /// Live Cobalt host process physical footprint in MiB (`task_vm_info.phys_footprint`), populated off-main.
    public var hostFootprintMB: Int?
    public var jitStats: UnkernelJITStats
    public var activePTYs: [UnkernelPTYInfo]
    public var services: UnkernelServiceStatus
    public var loopbackPort: UInt16?
    public var lastError: String?
    public var mcpAttachedCount: Int
    public var mcpPaused: Bool

    public static let initial = UnkernelSnapshot()

    public init(
        isSupported: Bool = true,
        state: UnkernelVMState = .cold,
        profile: UnkernelProfile = .full,
        rootfsVersion: String? = nil,
        kernelVersion: String? = nil,
        cpus: Int = 1,
        ramMB: Int = 0,
        memoryCapMB: Int = 512,
        jetsamLimitMB: Int? = nil,
        hostFootprintMB: Int? = nil,
        jitStats: UnkernelJITStats = .empty,
        activePTYs: [UnkernelPTYInfo] = [],
        services: UnkernelServiceStatus = .empty,
        loopbackPort: UInt16? = nil,
        lastError: String? = nil,
        mcpAttachedCount: Int = 0,
        mcpPaused: Bool = false
    ) {
        self.isSupported = isSupported
        self.state = state
        self.profile = profile
        self.rootfsVersion = rootfsVersion
        self.kernelVersion = kernelVersion
        self.cpus = cpus
        self.ramMB = ramMB
        self.memoryCapMB = memoryCapMB
        self.jetsamLimitMB = jetsamLimitMB
        self.hostFootprintMB = hostFootprintMB
        self.jitStats = jitStats
        self.activePTYs = activePTYs
        self.services = services
        self.loopbackPort = loopbackPort
        self.lastError = lastError
        self.mcpAttachedCount = mcpAttachedCount
        self.mcpPaused = mcpPaused
    }
}

/// Activity feed item surfaced in the Terminal `activity` tab and mirrored from MCP invocations.
public struct UnkernelActivityEvent: Sendable, Equatable, Identifiable, Codable {
    public let id: UUID
    public var caller: UnkernelCaller
    public var tool: String
    public var command: String
    public var startedAt: Date
    public var elapsedMs: Int
    public var exitCode: Int32?
    public var stdoutTail: String
    public var stderrTail: String
    public var running: Bool

    public init(
        id: UUID = UUID(),
        caller: UnkernelCaller,
        tool: String,
        command: String,
        startedAt: Date = Date(),
        elapsedMs: Int = 0,
        exitCode: Int32? = nil,
        stdoutTail: String = "",
        stderrTail: String = "",
        running: Bool = true
    ) {
        self.id = id
        self.caller = caller
        self.tool = tool
        self.command = command
        self.startedAt = startedAt
        self.elapsedMs = elapsedMs
        self.exitCode = exitCode
        self.stdoutTail = stdoutTail
        self.stderrTail = stderrTail
        self.running = running
    }
}

// MARK: - Command, HTTP, File & Smoke Results

/// Result of a non-interactive guest command execution.
public struct UnkernelExecResult: Sendable, Equatable, Codable {
    public var exitCode: Int32
    public var stdout: String
    public var stderr: String
    public var elapsedMs: Int
    public var timedOut: Bool
    public var truncated: Bool

    public init(
        exitCode: Int32,
        stdout: String,
        stderr: String,
        elapsedMs: Int = 0,
        timedOut: Bool = false,
        truncated: Bool = false
    ) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
        self.elapsedMs = elapsedMs
        self.timedOut = timedOut
        self.truncated = truncated
    }
}

/// Result of an HTTP request proxied into a guest-side TCP service port.
public struct UnkernelGuestHTTPResponse: Sendable, Equatable, Codable {
    public var status: Int
    public var headers: [String: String]
    public var body: Data
    public var elapsedMs: Int

    public init(
        status: Int,
        headers: [String: String] = [:],
        body: Data = Data(),
        elapsedMs: Int = 0
    ) {
        self.status = status
        self.headers = headers
        self.body = body
        self.elapsedMs = elapsedMs
    }

    public var bodyString: String? {
        String(data: body, encoding: .utf8)
    }
}

/// Individual check result inside an `UnkernelSmokeReport`.
public struct UnkernelSmokeCheck: Sendable, Equatable, Codable, Identifiable {
    public var id: String
    public var title: String
    public var ok: Bool
    public var headline: String
    public var detail: String

    public init(id: String, title: String, ok: Bool, headline: String, detail: String) {
        self.id = id
        self.title = title
        self.ok = ok
        self.headline = headline
        self.detail = detail
    }
}

/// Structured result from running the on-device Unkernel smoke/self-test suite.
public struct UnkernelSmokeReport: Sendable, Equatable, Codable {
    public var ok: Bool
    public var timestamp: String
    public var isSecureContext: Bool
    public var crossOriginIsolated: Bool
    public var jspiOk: Bool
    public var bootMs: Double?
    public var memoryMiB: Int?
    public var uname: String?
    public var jitMips: Double?
    public var wispOk: Bool?
    public var ninePOk: Bool?
    public var gcOk: Bool?
    public var jitStats: UnkernelJITStats?
    public var checks: [UnkernelSmokeCheck]
    public var error: String?

    public init(
        ok: Bool,
        timestamp: String = ISO8601DateFormatter().string(from: Date()),
        isSecureContext: Bool = true,
        crossOriginIsolated: Bool = true,
        jspiOk: Bool = true,
        bootMs: Double? = nil,
        memoryMiB: Int? = nil,
        uname: String? = nil,
        jitMips: Double? = nil,
        wispOk: Bool? = nil,
        ninePOk: Bool? = nil,
        gcOk: Bool? = nil,
        jitStats: UnkernelJITStats? = nil,
        checks: [UnkernelSmokeCheck] = [],
        error: String? = nil
    ) {
        self.ok = ok
        self.timestamp = timestamp
        self.isSecureContext = isSecureContext
        self.crossOriginIsolated = crossOriginIsolated
        self.jspiOk = jspiOk
        self.bootMs = bootMs
        self.memoryMiB = memoryMiB
        self.uname = uname
        self.jitMips = jitMips
        self.wispOk = wispOk
        self.ninePOk = ninePOk
        self.gcOk = gcOk
        self.jitStats = jitStats
        self.checks = checks
        self.error = error
    }
}

/// Directory entry returned from host-side or 9P mount inspection.
public struct UnkernelFileEntry: Sendable, Equatable, Codable, Identifiable {
    public var id: String { path }
    public var name: String
    public var path: String
    public var isDirectory: Bool
    public var isSymlink: Bool
    public var size: Int64
    public var mode: Int
    public var modifiedAt: Date?

    public init(
        name: String,
        path: String,
        isDirectory: Bool,
        isSymlink: Bool = false,
        size: Int64 = 0,
        mode: Int = 0o644,
        modifiedAt: Date? = nil
    ) {
        self.name = name
        self.path = path
        self.isDirectory = isDirectory
        self.isSymlink = isSymlink
        self.size = size
        self.mode = mode
        self.modifiedAt = modifiedAt
    }
}

// MARK: - Runtime Support, Boot & PTY Read Payloads

/// Capability check returned by the WebKit / JSPI environment.
public struct UnkernelSupportReport: Sendable, Equatable, Codable {
    public var supported: Bool
    public var isSecureContext: Bool
    public var crossOriginIsolated: Bool
    public var jspi: Bool
    public var wasm: Bool
    public var sharedArrayBuffer: Bool
    public var bigInt: Bool
    public var problems: [String]

    public init(
        supported: Bool,
        isSecureContext: Bool = true,
        crossOriginIsolated: Bool = true,
        jspi: Bool = true,
        wasm: Bool = true,
        sharedArrayBuffer: Bool = true,
        bigInt: Bool = true,
        problems: [String] = []
    ) {
        self.supported = supported
        self.isSecureContext = isSecureContext
        self.crossOriginIsolated = crossOriginIsolated
        self.jspi = jspi
        self.wasm = wasm
        self.sharedArrayBuffer = sharedArrayBuffer
        self.bigInt = bigInt
        self.problems = problems
    }
}

/// Options supplied when booting the Unkernel runtime.
public struct UnkernelBootOptions: Sendable, Equatable, Codable {
    public var profile: UnkernelProfile
    public var imageName: String
    public var cpus: Int
    public var memoryMiB: Int
    public var allowLanEgress: Bool
    public var env: [String: String]

    public init(
        profile: UnkernelProfile = .full,
        imageName: String? = nil,
        cpus: Int = 1,
        memoryMiB: Int? = nil,
        allowLanEgress: Bool = false,
        env: [String: String] = [:]
    ) {
        self.profile = profile
        self.imageName = imageName ?? profile.defaultImageName
        self.cpus = max(1, cpus)
        self.memoryMiB = memoryMiB ?? profile.defaultMemoryCapMB
        self.allowLanEgress = allowLanEgress
        self.env = env
    }
}

/// Metadata returned by `UnkernelRuntime.boot(_:)`.
public struct UnkernelBootResult: Sendable, Equatable, Codable {
    public var rootfsVersion: String?
    public var kernelVersion: String?
    public var cpus: Int
    public var memoryMiB: Int
    public var bootMs: Double
    public var services: UnkernelServiceStatus

    public init(
        rootfsVersion: String? = nil,
        kernelVersion: String? = nil,
        cpus: Int = 1,
        memoryMiB: Int = 512,
        bootMs: Double = 0,
        services: UnkernelServiceStatus = .empty
    ) {
        self.rootfsVersion = rootfsVersion
        self.kernelVersion = kernelVersion
        self.cpus = cpus
        self.memoryMiB = memoryMiB
        self.bootMs = bootMs
        self.services = services
    }
}

/// Cursor-based read from a PTY's circular output buffer (for MCP `kernel_pty_read` and UI replay).
public struct UnkernelPTYReadResult: Sendable, Equatable, Codable {
    public var sessionId: String
    public var data: Data
    public var text: String
    public var strippedText: String
    public var nextSeq: UInt64
    public var droppedBytes: Int
    public var exited: Bool
    public var exitCode: Int32?

    public init(
        sessionId: String,
        data: Data,
        text: String,
        strippedText: String,
        nextSeq: UInt64,
        droppedBytes: Int,
        exited: Bool,
        exitCode: Int32?
    ) {
        self.sessionId = sessionId
        self.data = data
        self.text = text
        self.strippedText = strippedText
        self.nextSeq = nextSeq
        self.droppedBytes = droppedBytes
        self.exited = exited
        self.exitCode = exitCode
    }
}

/// Metadata returned when opening a non-PTY ACP stdio pipe process inside the guest.
public struct UnkernelACPSessionInfo: Sendable, Equatable, Codable {
    public var sessionId: String
    public var pid: Int?

    public init(sessionId: String, pid: Int? = nil) {
        self.sessionId = sessionId
        self.pid = pid
    }
}

/// Asynchronous events emitted by a non-PTY ACP stdio pipe process inside the guest.
public enum UnkernelACPEvent: Sendable, Equatable {
    case message(sessionId: String, line: String)
    case stderr(sessionId: String, line: String)
    case exit(sessionId: String, exitCode: Int32)
}

// MARK: - Errors

/// Typed errors surfaced by `UnkernelEngine`, runtimes, and bridges.
public enum UnkernelError: Error, LocalizedError, Sendable, Equatable {
    case unsupported(String)
    case imageNotInstalled(name: String)
    case notBooted
    case throttled(String)
    case bootFailed(String)
    case timeout(String)
    case ptyLimitReached(max: Int)
    case ptyNotFound(String)
    case mcpPaused
    case rpcError(code: String, message: String)
    case readOnlyMount(String)
    case pathTraversal(String)
    case webContentTerminated(String)
    case serverFailed(String)
    case invalidResponse(String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case let .unsupported(reason): "Unkernel is not supported on this device: \(reason)"
        case let .imageNotInstalled(name): "Rootfs image '\(name)' is not installed. Download or import it to boot Unkernel."
        case .notBooted: "Unkernel VM is not booted."
        case let .throttled(reason): "Unkernel VM is paused due to system thermal/memory pressure: \(reason)"
        case let .bootFailed(reason): "Unkernel VM failed to boot: \(reason)"
        case let .timeout(op): "Unkernel operation timed out: \(op)"
        case let .ptyLimitReached(max): "Maximum concurrent PTY limit reached (\(max))."
        case let .ptyNotFound(id): "PTY session not found: \(id)"
        case .mcpPaused: "MCP access to Unkernel is currently paused."
        case let .rpcError(code, message): "Unkernel RPC error [\(code)]: \(message)"
        case let .readOnlyMount(path): "Mount is read-only: \(path)"
        case let .pathTraversal(path): "Path escapes mount jail: \(path)"
        case let .webContentTerminated(reason): "WebKit content process terminated: \(reason)"
        case let .serverFailed(reason): "Unkernel loopback server failed: \(reason)"
        case let .invalidResponse(reason): "Invalid Unkernel runtime response: \(reason)"
        case .cancelled: "Unkernel operation was cancelled."
        }
    }
}
