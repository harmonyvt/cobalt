import Foundation

// MARK: - Connection State

/// Lifecycle state of an Agent Client Protocol (`fx acp`) session running inside Unkernel.
public enum UnkernelACPConnectionState: String, Sendable, Equatable {
    case idle
    case starting
    case ready
    case streaming
    case waitingPermission
    case errored
    case closed

    /// True while the ACP session is actively booting, streaming a turn, or waiting on a tool approval.
    public var isActive: Bool {
        switch self {
        case .starting, .streaming, .waitingPermission:
            return true
        case .idle, .ready, .errored, .closed:
            return false
        }
    }
}

// MARK: - Tool Call, Permission & Plan Models

/// One tool execution surfaced by `session/update` (`tool_call` / `tool_call_update`).
public struct UnkernelACPToolCall: Sendable, Equatable, Identifiable, Codable {
    public enum Status: String, Sendable, Equatable, Codable {
        case pending
        case inProgress
        case completed
        case failed
    }

    public let id: String
    public var title: String
    public var kind: String
    public var status: Status
    public var command: String?
    public var output: String
    public var elapsedMs: Int?
    public var artifactPaths: [String]

    public init(
        id: String,
        title: String,
        kind: String = "other",
        status: Status = .pending,
        command: String? = nil,
        output: String = "",
        elapsedMs: Int? = nil,
        artifactPaths: [String] = []
    ) {
        self.id = id
        self.title = title
        self.kind = kind
        self.status = status
        self.command = command
        self.output = output
        self.elapsedMs = elapsedMs
        self.artifactPaths = artifactPaths
    }
}

/// One selectable approval option inside an agent `session/request_permission` prompt.
public struct UnkernelACPPermissionOption: Sendable, Equatable, Identifiable {
    public let id: String
    public var name: String
    public var kind: String

    public init(
        id: String,
        name: String,
        kind: String = "allow_once"
    ) {
        self.id = id
        self.name = name
        self.kind = kind
    }
}

/// Pending agent→client `session/request_permission` request awaiting user approval or rejection.
public struct UnkernelACPPermissionRequest: Sendable, Equatable, Identifiable {
    /// JSON-RPC request identifier echoed back in the client response.
    public let id: String
    public var toolCallId: String?
    public var title: String
    public var command: String?
    public var options: [UnkernelACPPermissionOption]

    public init(
        id: String,
        toolCallId: String? = nil,
        title: String,
        command: String? = nil,
        options: [UnkernelACPPermissionOption] = []
    ) {
        self.id = id
        self.toolCallId = toolCallId
        self.title = title
        self.command = command
        self.options = options
    }
}

/// One step in the agent's current execution plan (`session/update` variant `plan`).
public struct UnkernelACPPlanStep: Sendable, Equatable, Identifiable, Codable {
    public enum Status: String, Sendable, Equatable, Codable {
        case pending
        case inProgress
        case completed
        case failed
    }

    public let id: String
    public var content: String
    public var status: Status

    public init(
        id: String,
        content: String,
        status: Status = .pending
    ) {
        self.id = id
        self.content = content
        self.status = status
    }
}

// MARK: - Chat Message & Snapshot

/// One message in an Unkernel ACP conversation (user prompt, streaming assistant turn, or agent notice).
public struct UnkernelACPMessage: Sendable, Equatable, Identifiable, Codable {
    public enum Role: String, Sendable, Equatable, Codable {
        case user
        case assistant
        case notice
    }

    public let id: String
    public var role: Role
    public var text: String
    public var thought: String
    public var toolCalls: [UnkernelACPToolCall]
    public var plan: [UnkernelACPPlanStep]
    public var artifactPaths: [String]
    public var createdAt: Date
    public var isStreaming: Bool

    public init(
        id: String = UUID().uuidString,
        role: Role,
        text: String = "",
        thought: String = "",
        toolCalls: [UnkernelACPToolCall] = [],
        plan: [UnkernelACPPlanStep] = [],
        artifactPaths: [String] = [],
        createdAt: Date = Date(),
        isStreaming: Bool = false
    ) {
        self.id = id
        self.role = role
        self.text = text
        self.thought = thought
        self.toolCalls = toolCalls
        self.plan = plan
        self.artifactPaths = artifactPaths
        self.createdAt = createdAt
        self.isStreaming = isStreaming
    }
}

/// Immutable, equality-gated state snapshot published by `UnkernelACPClient` (ARCHITECTURE.md Rule 2).
public struct UnkernelACPSnapshot: Sendable, Equatable {
    public var state: UnkernelACPConnectionState
    public var agentName: String?
    public var agentVersion: String?
    public var acpSessionId: String?
    public var messages: [UnkernelACPMessage]
    public var pendingPermission: UnkernelACPPermissionRequest?
    public var availableCommands: [String]
    public var lastError: String?
    public var isActive: Bool

    public static let initial = UnkernelACPSnapshot()

    public init(
        state: UnkernelACPConnectionState = .idle,
        agentName: String? = nil,
        agentVersion: String? = nil,
        acpSessionId: String? = nil,
        messages: [UnkernelACPMessage] = [],
        pendingPermission: UnkernelACPPermissionRequest? = nil,
        availableCommands: [String] = [],
        lastError: String? = nil,
        isActive: Bool? = nil
    ) {
        self.state = state
        self.agentName = agentName
        self.agentVersion = agentVersion
        self.acpSessionId = acpSessionId
        self.messages = messages
        self.pendingPermission = pendingPermission
        self.availableCommands = availableCommands
        self.lastError = lastError
        self.isActive = isActive ?? state.isActive
    }
}

// MARK: - Errors

/// Typed errors surfaced by `UnkernelACPClient`.
public enum UnkernelACPError: Error, LocalizedError, Sendable, Equatable {
    case notConnected
    case alreadyStreaming
    case rpcError(code: Int, message: String)
    case invalidResponse(String)
    case processExited(exitCode: Int32, stderr: String?)
    case timeout(String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .notConnected:
            return "ACP session is not connected."
        case .alreadyStreaming:
            return "An ACP prompt is already running."
        case let .rpcError(code, message):
            return "ACP RPC error (\(code)): \(message)"
        case let .invalidResponse(detail):
            return "Invalid ACP response: \(detail)"
        case let .processExited(exitCode, stderr):
            if let stderr, !stderr.isEmpty {
                return "ACP process exited (\(exitCode)): \(stderr)"
            }
            return "ACP process exited with code \(exitCode)."
        case let .timeout(method):
            return "ACP request timed out: \(method)"
        case .cancelled:
            return "ACP request was cancelled."
        }
    }
}

// MARK: - Media Artifact Extraction

/// Extracts deduped `/mnt/io/<filename>` media paths from ACP tool inputs, tool outputs, and assistant text.
public enum UnkernelACPArtifactExtractor {
    public static let supportedExtensions: Set<String> = [
        "mp4", "mov", "webm", "webp", "gif", "jpg", "jpeg", "png", "mp3", "m4a", "wav",
    ]

    private static let pattern: NSRegularExpression = {
        // Matches `/mnt/io/...` media files cleanly without capturing trailing punctuation.
        try! NSRegularExpression(
            pattern: #"\/mnt\/io\/[A-Za-z0-9._\-\/]+\.(?:mp4|mov|webm|webp|gif|jpg|jpeg|png|mp3|m4a|wav)\b"#,
            options: [.caseInsensitive]
        )
    }()

    /// Extracts all unique `/mnt/io/...` media paths in first-seen order.
    public static func extract(from text: String) -> [String] {
        guard text.contains("/mnt/io/") else { return [] }
        let ns = text as NSString
        let range = NSRange(location: 0, length: ns.length)
        let matches = pattern.matches(in: text, options: [], range: range)
        guard !matches.isEmpty else { return [] }

        var seen: Set<String> = []
        var out: [String] = []
        for match in matches {
            let candidate = ns.substring(with: match.range)
            guard !candidate.contains(".."), !candidate.contains("//") else { continue }
            if seen.insert(candidate).inserted {
                out.append(candidate)
            }
        }
        return out
    }

    /// Merges newly discovered paths into `existing`, preserving first-seen order and avoiding duplicates.
    public static func merge(_ existing: [String], adding incoming: [String]) -> [String] {
        guard !incoming.isEmpty else { return existing }
        var seen = Set(existing)
        var result = existing
        for path in incoming where !path.contains("..") && !path.contains("//") {
            if seen.insert(path).inserted {
                result.append(path)
            }
        }
        return result
    }
}
