import Foundation

// MARK: - Dynamic Sendable JSON Value

/// Strict-concurrency-safe dynamic JSON value used across MCP JSON-RPC payloads,
/// tool input schemas, and `structuredContent` responses.
public enum UnkernelMcpJSONValue: Sendable, Equatable, Codable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([UnkernelMcpJSONValue])
    case object([String: UnkernelMcpJSONValue])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let b = try? container.decode(Bool.self) {
            self = .bool(b)
        } else if let i = try? container.decode(Int64.self) {
            self = .int(i)
        } else if let d = try? container.decode(Double.self) {
            self = .double(d)
        } else if let s = try? container.decode(String.self) {
            self = .string(s)
        } else if let a = try? container.decode([UnkernelMcpJSONValue].self) {
            self = .array(a)
        } else if let o = try? container.decode([String: UnkernelMcpJSONValue].self) {
            self = .object(o)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case let .bool(b):
            try container.encode(b)
        case let .int(i):
            try container.encode(i)
        case let .double(d):
            try container.encode(d)
        case let .string(s):
            try container.encode(s)
        case let .array(a):
            try container.encode(a)
        case let .object(o):
            try container.encode(o)
        }
    }

    public var isNull: Bool {
        if case .null = self { return true }
        return false
    }

    public var boolValue: Bool? {
        if case let .bool(b) = self { return b }
        return nil
    }

    public var intValue: Int? {
        switch self {
        case let .int(i): return Int(exactly: i)
        case let .double(d) where d.isFinite && d.rounded() == d: return Int(exactly: d)
        default: return nil
        }
    }

    public var int64Value: Int64? {
        switch self {
        case let .int(i): return i
        case let .double(d) where d.isFinite && d.rounded() == d: return Int64(exactly: d)
        default: return nil
        }
    }

    public var doubleValue: Double? {
        switch self {
        case let .double(d): return d
        case let .int(i): return Double(i)
        default: return nil
        }
    }

    public var stringValue: String? {
        if case let .string(s) = self { return s }
        return nil
    }

    public var arrayValue: [UnkernelMcpJSONValue]? {
        if case let .array(a) = self { return a }
        return nil
    }

    public var objectValue: [String: UnkernelMcpJSONValue]? {
        if case let .object(o) = self { return o }
        return nil
    }

    public subscript(key: String) -> UnkernelMcpJSONValue? {
        guard case let .object(o) = self else { return nil }
        return o[key]
    }

    public func encodeToData(sortedKeys: Bool = false, prettyPrinted: Bool = false) throws -> Data {
        let encoder = JSONEncoder()
        var formatting: JSONEncoder.OutputFormatting = []
        if sortedKeys { formatting.insert(.sortedKeys) }
        if prettyPrinted { formatting.insert(.prettyPrinted) }
        encoder.outputFormatting = formatting
        return try encoder.encode(self)
    }

    public func encodeToString(sortedKeys: Bool = true, prettyPrinted: Bool = false) -> String {
        guard let data = try? encodeToData(sortedKeys: sortedKeys, prettyPrinted: prettyPrinted) else {
            return "{}"
        }
        return String(decoding: data, as: UTF8.self)
    }

    public static func from(_ value: Int) -> UnkernelMcpJSONValue { .int(Int64(value)) }
    public static func from(_ value: Int32) -> UnkernelMcpJSONValue { .int(Int64(value)) }
    public static func from(_ value: Int64) -> UnkernelMcpJSONValue { .int(value) }
    public static func from(_ value: UInt64) -> UnkernelMcpJSONValue {
        .int(value > UInt64(Int64.max) ? Int64.max : Int64(value))
    }
    public static func from(_ value: Double) -> UnkernelMcpJSONValue { .double(value) }
    public static func from(_ value: Bool) -> UnkernelMcpJSONValue { .bool(value) }
    public static func from(_ value: String) -> UnkernelMcpJSONValue { .string(value) }
    public static func optionalString(_ value: String?) -> UnkernelMcpJSONValue {
        value.map(UnkernelMcpJSONValue.string) ?? .null
    }
    public static func optionalInt(_ value: Int?) -> UnkernelMcpJSONValue {
        value.map { .int(Int64($0)) } ?? .null
    }
    public static func optionalInt32(_ value: Int32?) -> UnkernelMcpJSONValue {
        value.map { .int(Int64($0)) } ?? .null
    }
    public static func optionalInt64(_ value: Int64?) -> UnkernelMcpJSONValue {
        value.map(UnkernelMcpJSONValue.int) ?? .null
    }
    public static func optionalDouble(_ value: Double?) -> UnkernelMcpJSONValue {
        value.map(UnkernelMcpJSONValue.double) ?? .null
    }
}

// MARK: - JSON-RPC 2.0 Types

public enum UnkernelMcpRequestID: Sendable, Equatable, Codable {
    case string(String)
    case int(Int64)
    case null

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let i = try? container.decode(Int64.self) {
            self = .int(i)
        } else if let s = try? container.decode(String.self) {
            self = .string(s)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "JSON-RPC id must be string, integer, or null")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case let .string(s): try container.encode(s)
        case let .int(i): try container.encode(i)
        case .null: try container.encodeNil()
        }
    }
}

public struct UnkernelMcpRPCRequest: Sendable, Equatable, Codable {
    public let jsonrpc: String
    public let id: UnkernelMcpRequestID?
    public let method: String
    public let params: UnkernelMcpJSONValue?

    public init(
        jsonrpc: String = "2.0",
        id: UnkernelMcpRequestID? = nil,
        method: String,
        params: UnkernelMcpJSONValue? = nil
    ) {
        self.jsonrpc = jsonrpc
        self.id = id
        self.method = method
        self.params = params
    }

    public var isNotification: Bool {
        id == nil
    }
}

public struct UnkernelMcpRPCError: Sendable, Equatable, Codable {
    public static let parseErrorCode = -32700
    public static let invalidRequestCode = -32600
    public static let methodNotFoundCode = -32601
    public static let invalidParamsCode = -32602
    public static let internalErrorCode = -32603
    public static let mcpPausedCode = -32001
    public static let resourceNotFoundCode = -32002

    public let code: Int
    public let message: String
    public let data: UnkernelMcpJSONValue?

    public init(code: Int, message: String, data: UnkernelMcpJSONValue? = nil) {
        self.code = code
        self.message = message
        self.data = data
    }

    public static let mcpPaused = UnkernelMcpRPCError(
        code: mcpPausedCode,
        message: "MCP paused by user on device"
    )
}

public struct UnkernelMcpRPCResponse: Sendable, Equatable, Codable {
    public let jsonrpc: String
    public let id: UnkernelMcpRequestID
    public let result: UnkernelMcpJSONValue?
    public let error: UnkernelMcpRPCError?

    public init(id: UnkernelMcpRequestID, result: UnkernelMcpJSONValue) {
        self.jsonrpc = "2.0"
        self.id = id
        self.result = result
        self.error = nil
    }

    public init(id: UnkernelMcpRequestID, error: UnkernelMcpRPCError) {
        self.jsonrpc = "2.0"
        self.id = id
        self.result = nil
        self.error = error
    }

    private enum CodingKeys: String, CodingKey {
        case jsonrpc
        case id
        case result
        case error
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(jsonrpc, forKey: .jsonrpc)
        try container.encode(id, forKey: .id)
        if let error {
            try container.encode(error, forKey: .error)
        } else if let result {
            try container.encode(result, forKey: .result)
        } else {
            try container.encode(UnkernelMcpJSONValue.object([:]), forKey: .result)
        }
    }
}

// MARK: - MCP Tool & Resource Definitions

public struct UnkernelMcpToolAnnotations: Sendable, Equatable, Codable {
    public let readOnlyHint: Bool?
    public let destructiveHint: Bool?
    public let idempotentHint: Bool?
    public let openWorldHint: Bool?

    public init(
        readOnlyHint: Bool? = nil,
        destructiveHint: Bool? = nil,
        idempotentHint: Bool? = nil,
        openWorldHint: Bool? = nil
    ) {
        self.readOnlyHint = readOnlyHint
        self.destructiveHint = destructiveHint
        self.idempotentHint = idempotentHint
        self.openWorldHint = openWorldHint
    }

    public func toJSONValue() -> UnkernelMcpJSONValue {
        var dict: [String: UnkernelMcpJSONValue] = [:]
        if let readOnlyHint { dict["readOnlyHint"] = .bool(readOnlyHint) }
        if let destructiveHint { dict["destructiveHint"] = .bool(destructiveHint) }
        if let idempotentHint { dict["idempotentHint"] = .bool(idempotentHint) }
        if let openWorldHint { dict["openWorldHint"] = .bool(openWorldHint) }
        return .object(dict)
    }
}

public struct UnkernelMcpToolDefinition: Sendable, Equatable {
    public let name: String
    public let description: String
    public let inputSchema: UnkernelMcpJSONValue
    public let annotations: UnkernelMcpToolAnnotations?

    public init(
        name: String,
        description: String,
        inputSchema: UnkernelMcpJSONValue,
        annotations: UnkernelMcpToolAnnotations? = nil
    ) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
        self.annotations = annotations
    }

    public func toJSONValue() -> UnkernelMcpJSONValue {
        var dict: [String: UnkernelMcpJSONValue] = [
            "name": .string(name),
            "description": .string(description),
            "inputSchema": inputSchema,
        ]
        if let annotations {
            dict["annotations"] = annotations.toJSONValue()
        }
        return .object(dict)
    }
}

public struct UnkernelMcpToolCallResult: Sendable, Equatable {
    public let text: String
    public let structuredContent: UnkernelMcpJSONValue?
    public let isError: Bool

    public init(
        text: String,
        structuredContent: UnkernelMcpJSONValue? = nil,
        isError: Bool = false
    ) {
        self.text = text
        self.structuredContent = structuredContent
        self.isError = isError
    }

    public static func success(_ structured: UnkernelMcpJSONValue) -> UnkernelMcpToolCallResult {
        let rendered = UnkernelMcpProtocol.truncateText(structured.encodeToString(sortedKeys: true))
        return UnkernelMcpToolCallResult(text: rendered, structuredContent: structured, isError: false)
    }

    public static func error(_ message: String, structured: UnkernelMcpJSONValue? = nil) -> UnkernelMcpToolCallResult {
        UnkernelMcpToolCallResult(
            text: UnkernelMcpProtocol.truncateText(message),
            structuredContent: structured,
            isError: true
        )
    }

    public func toJSONValue() -> UnkernelMcpJSONValue {
        var dict: [String: UnkernelMcpJSONValue] = [
            "content": .array([
                .object([
                    "type": .string("text"),
                    "text": .string(text),
                ]),
            ]),
        ]
        if let structuredContent {
            dict["structuredContent"] = structuredContent
        }
        if isError {
            dict["isError"] = .bool(true)
        }
        return .object(dict)
    }
}

public struct UnkernelMcpResourceDefinition: Sendable, Equatable {
    public let uri: String
    public let name: String
    public let description: String
    public let mimeType: String

    public init(uri: String, name: String, description: String, mimeType: String) {
        self.uri = uri
        self.name = name
        self.description = description
        self.mimeType = mimeType
    }

    public func toJSONValue() -> UnkernelMcpJSONValue {
        .object([
            "uri": .string(uri),
            "name": .string(name),
            "description": .string(description),
            "mimeType": .string(mimeType),
        ])
    }
}

public struct UnkernelMcpResourceTemplateDefinition: Sendable, Equatable {
    public let uriTemplate: String
    public let name: String
    public let description: String
    public let mimeType: String

    public init(uriTemplate: String, name: String, description: String, mimeType: String) {
        self.uriTemplate = uriTemplate
        self.name = name
        self.description = description
        self.mimeType = mimeType
    }

    public func toJSONValue() -> UnkernelMcpJSONValue {
        .object([
            "uriTemplate": .string(uriTemplate),
            "name": .string(name),
            "description": .string(description),
            "mimeType": .string(mimeType),
        ])
    }
}

// MARK: - Protocol Constants, Tool Catalog & Resource Templates

public enum UnkernelMcpProtocol {
    public static let supportedVersions: [String] = [
        "2025-11-25",
        "2025-06-18",
        "2025-03-26",
        "2024-11-05",
    ]
    public static let latestVersion = "2025-11-25"
    public static let serverName = "capystore-kernel"
    public static let serverVersion = "1.0.0"
    public static let maxResultChars = 200_000
    public static let maxBatchSize = 20

    public static let instructions = """
        capystore-kernel exposes the local on-device Unkernel Linux VM directly over Streamable HTTP with zero cloud relay hop. \
        Use kernel_status to inspect VM state, kernel_boot to boot or restart, kernel_exec for one-shot commands, \
        kernel_pty_* for interactive shells (up to 3 concurrent PTYs), kernel_fs_* for files jailed to /mnt/io (read-write) \
        and /mnt/library (read-only), kernel_media_fetch to download media via the device network into /mnt/io, \
        and kernel_smokeTest for on-device health diagnostics.
        """

    public static func negotiateProtocolVersion(_ requested: String?) -> String {
        if let requested, supportedVersions.contains(requested) {
            return requested
        }
        return latestVersion
    }

    public static func truncateText(_ text: String) -> String {
        guard text.count > maxResultChars else { return text }
        let idx = text.index(text.startIndex, offsetBy: maxResultChars)
        return String(text[..<idx]) + "… (cut: ask for less, e.g. a smaller limit)"
    }

    public static func initializeResult(requestedProtocolVersion: String?) -> UnkernelMcpJSONValue {
        let version = negotiateProtocolVersion(requestedProtocolVersion)
        return .object([
            "protocolVersion": .string(version),
            "capabilities": .object([
                "tools": .object([:]),
                "resources": .object([:]),
            ]),
            "serverInfo": .object([
                "name": .string(serverName),
                "version": .string(serverVersion),
            ]),
            "instructions": .string(instructions),
        ])
    }

    // MARK: - Exact 12 Tool Definitions (Parity with deploy/cloudflare/api/src/registry/ops/kernel.ts)

    public static let toolDefinitions: [UnkernelMcpToolDefinition] = [
        // 1. kernel_status
        UnkernelMcpToolDefinition(
            name: "kernel_status",
            description: "Check whether Harmony's on-device Unkernel Linux VM (iPhone/Mac) is attached and list connected or recently seen devices.",
            inputSchema: objectSchema(properties: [:]),
            annotations: UnkernelMcpToolAnnotations(readOnlyHint: true)
        ),
        // 2. kernel_boot
        UnkernelMcpToolDefinition(
            name: "kernel_boot",
            description: "Boot or restart the attached device's Unkernel Linux VM with the chosen rootfs profile and memory cap.",
            inputSchema: objectSchema(properties: [
                "device_id": deviceIdProperty,
                "profile": enumProperty(["full", "workbench"], description: "rootfs profile to boot"),
                "memory_mb": intProperty(min: 256, max: 512, description: "guest VM RAM cap in MiB (256..512)"),
                "restart": boolProperty(description: "force a clean VM reboot if already running"),
            ]),
            annotations: UnkernelMcpToolAnnotations(readOnlyHint: false)
        ),
        // 3. kernel_exec
        UnkernelMcpToolDefinition(
            name: "kernel_exec",
            description: "Run a shell command on the attached iPhone/Mac Unkernel Linux VM and return exit code, stdout, stderr, timing and RAM.",
            inputSchema: objectSchema(
                properties: [
                    "cmd": stringProperty(minLength: 1, maxLength: 8000, description: "shell command to run inside the device's Unkernel Linux VM"),
                    "cwd": stringProperty(minLength: 1, maxLength: 1024, description: "working directory inside the guest"),
                    "env": .object([
                        "type": .string("object"),
                        "additionalProperties": .object(["type": .string("string")]),
                        "description": .string("extra environment variables"),
                    ]),
                    "timeout_s": intProperty(min: 1, max: 120, description: "command timeout in seconds (1..120)"),
                    "max_bytes": intProperty(min: 1024, max: 262144, description: "max stdout/stderr bytes returned (1024..262144)"),
                    "device_id": deviceIdProperty,
                ],
                required: ["cmd"]
            ),
            annotations: UnkernelMcpToolAnnotations(readOnlyHint: false)
        ),
        // 4. kernel_pty_open
        UnkernelMcpToolDefinition(
            name: "kernel_pty_open",
            description: "Open an interactive PTY shell session inside the attached device's Unkernel Linux VM.",
            inputSchema: objectSchema(properties: [
                "name": stringProperty(minLength: 1, maxLength: 128, description: "optional label for the PTY session"),
                "shell": stringProperty(minLength: 1, maxLength: 256, description: "shell binary (default /bin/sh or /bin/bash)"),
                "cwd": stringProperty(minLength: 1, maxLength: 1024, description: "initial working directory"),
                "cols": intProperty(min: 20, max: 300, description: "terminal width in columns (20..300)"),
                "rows": intProperty(min: 5, max: 120, description: "terminal height in rows (5..120)"),
                "device_id": deviceIdProperty,
            ]),
            annotations: UnkernelMcpToolAnnotations(readOnlyHint: false)
        ),
        // 5. kernel_pty_write
        UnkernelMcpToolDefinition(
            name: "kernel_pty_write",
            description: "Write text or send a control signal (SIGINT, SIGTERM, EOF) to an open device kernel PTY session.",
            inputSchema: objectSchema(
                properties: [
                    "session_id": stringProperty(minLength: 1, maxLength: 128, description: "PTY session id from kernel_pty_open"),
                    "data": stringProperty(description: "input bytes/text to write to the PTY"),
                    "enter": boolProperty(description: "append a newline after data"),
                    "signal": enumProperty(["SIGINT", "SIGTERM", "EOF"], description: "control signal to send to the PTY"),
                    "device_id": deviceIdProperty,
                ],
                required: ["session_id"]
            ),
            annotations: UnkernelMcpToolAnnotations(readOnlyHint: false)
        ),
        // 6. kernel_pty_read
        UnkernelMcpToolDefinition(
            name: "kernel_pty_read",
            description: "Read buffered output from an open device kernel PTY session, optionally waiting up to 5 s for new bytes.",
            inputSchema: objectSchema(
                properties: [
                    "session_id": stringProperty(minLength: 1, maxLength: 128, description: "PTY session id from kernel_pty_open"),
                    "since_seq": intProperty(min: 0, description: "read output strictly after this sequence number"),
                    "wait_ms": intProperty(min: 0, max: 5000, description: "long-poll up to this many ms for new output (0..5000)"),
                    "strip_ansi": boolProperty(description: "strip ANSI escape sequences from returned text"),
                    "device_id": deviceIdProperty,
                ],
                required: ["session_id"]
            ),
            annotations: UnkernelMcpToolAnnotations(readOnlyHint: true)
        ),
        // 7. kernel_pty_close
        UnkernelMcpToolDefinition(
            name: "kernel_pty_close",
            description: "Close an open device kernel PTY session and terminate its shell.",
            inputSchema: objectSchema(
                properties: [
                    "session_id": stringProperty(minLength: 1, maxLength: 128, description: "PTY session id to close"),
                    "device_id": deviceIdProperty,
                ],
                required: ["session_id"]
            ),
            annotations: UnkernelMcpToolAnnotations(readOnlyHint: false)
        ),
        // 8. kernel_fs_list
        UnkernelMcpToolDefinition(
            name: "kernel_fs_list",
            description: "List files and directories inside the attached device's Unkernel Linux VM (jailed to /mnt/io and /mnt/library).",
            inputSchema: objectSchema(properties: [
                "path": stringProperty(minLength: 1, maxLength: 1024, description: "directory path in the guest (default /mnt/io)"),
                "max_entries": intProperty(min: 1, max: 500, description: "max directory entries to return (1..500)"),
                "device_id": deviceIdProperty,
            ]),
            annotations: UnkernelMcpToolAnnotations(readOnlyHint: true)
        ),
        // 9. kernel_fs_read
        UnkernelMcpToolDefinition(
            name: "kernel_fs_read",
            description: "Read a slice of a file (utf8 or base64, up to 256 KiB per call) from the attached device's Unkernel Linux VM (jailed to /mnt/io and /mnt/library).",
            inputSchema: objectSchema(
                properties: [
                    "path": stringProperty(minLength: 1, maxLength: 1024, description: "file path inside the guest"),
                    "offset": intProperty(min: 0, description: "byte offset to start reading from"),
                    "max_bytes": intProperty(min: 1, max: 262144, description: "maximum bytes to read (1..262144)"),
                    "encoding": enumProperty(["utf8", "base64"], description: "content encoding (default utf8)"),
                    "device_id": deviceIdProperty,
                ],
                required: ["path"]
            ),
            annotations: UnkernelMcpToolAnnotations(readOnlyHint: true)
        ),
        // 10. kernel_fs_write
        UnkernelMcpToolDefinition(
            name: "kernel_fs_write",
            description: "Write or append text or base64 bytes to a file inside /mnt/io on the attached device's Unkernel Linux VM.",
            inputSchema: objectSchema(
                properties: [
                    "path": stringProperty(minLength: 1, maxLength: 1024, description: "destination file path inside /mnt/io"),
                    "content": stringProperty(description: "file content (utf8 text or base64 bytes)"),
                    "encoding": enumProperty(["utf8", "base64"], description: "content encoding (default utf8)"),
                    "append": boolProperty(description: "append instead of truncating"),
                    "mode": enumProperty(["0644", "0755"], description: "POSIX file mode (0644 or 0755)"),
                    "device_id": deviceIdProperty,
                ],
                required: ["path", "content"]
            ),
            annotations: UnkernelMcpToolAnnotations(readOnlyHint: false)
        ),
        // 11. kernel_media_fetch
        UnkernelMcpToolDefinition(
            name: "kernel_media_fetch",
            description: "Fetch media from the attached device's network using Unkernel's cobalt/yt-dlp tools, saving into /mnt/io.",
            inputSchema: objectSchema(
                properties: [
                    "url": stringProperty(minLength: 1, maxLength: 2048, description: "media URL to fetch from the device's residential/mobile network"),
                    "engine": enumProperty(["auto", "cobalt", "ytdlp"], description: "downloader engine (default auto)"),
                    "output_name": stringProperty(minLength: 1, maxLength: 200, description: "filename inside /mnt/io"),
                    "save_to_library": boolProperty(description: "upload the fetched file to Harmony's library"),
                    "public": boolProperty(description: "when saving to library, also create a public share link"),
                    "title": stringProperty(maxLength: 200, description: "optional title when saving to library"),
                    "device_id": deviceIdProperty,
                ],
                required: ["url"]
            ),
            annotations: UnkernelMcpToolAnnotations(readOnlyHint: false)
        ),
        // 12. kernel_smokeTest
        UnkernelMcpToolDefinition(
            name: "kernel_smokeTest",
            description: "Run the on-device Unkernel health and performance smoke test (JSPI, JIT MIPS, Wisp TLS, pipe3, RAM and Jetsam margin).",
            inputSchema: objectSchema(properties: [
                "device_id": deviceIdProperty,
                "iterations": intProperty(min: 1, max: 5, description: "number of smoke-test iterations (1..5)"),
            ]),
            annotations: UnkernelMcpToolAnnotations(readOnlyHint: true)
        ),
    ]

    // MARK: - MCP Resources & Templates

    public static let staticResources: [UnkernelMcpResourceDefinition] = [
        UnkernelMcpResourceDefinition(
            uri: "kernel://status",
            name: "kernel-status",
            description: "Live status snapshot of the on-device Unkernel Linux VM, services, RAM, and active PTYs.",
            mimeType: "application/json"
        ),
    ]

    public static let resourceTemplates: [UnkernelMcpResourceTemplateDefinition] = [
        UnkernelMcpResourceTemplateDefinition(
            uriTemplate: "kernel://pty/{session_id}/scrollback",
            name: "pty-scrollback",
            description: "Buffered scrollback text for an interactive Unkernel PTY session.",
            mimeType: "text/plain"
        ),
        UnkernelMcpResourceTemplateDefinition(
            uriTemplate: "kernel://files/{path}",
            name: "kernel-files",
            description: "Read a file or list a directory strictly jailed to /mnt/io or /mnt/library.",
            mimeType: "application/octet-stream"
        ),
    ]

    // MARK: - JSON Schema Builders

    private static let deviceIdProperty = stringProperty(
        minLength: 1,
        maxLength: 128,
        description: "target device id (defaults to most recently active attached device)"
    )

    private static func objectSchema(
        properties: [String: UnkernelMcpJSONValue],
        required: [String] = []
    ) -> UnkernelMcpJSONValue {
        var schema: [String: UnkernelMcpJSONValue] = [
            "type": .string("object"),
            "properties": .object(properties),
            "additionalProperties": .bool(false),
        ]
        if !required.isEmpty {
            schema["required"] = .array(required.map(UnkernelMcpJSONValue.string))
        }
        return .object(schema)
    }

    private static func stringProperty(
        minLength: Int? = nil,
        maxLength: Int? = nil,
        description: String
    ) -> UnkernelMcpJSONValue {
        var dict: [String: UnkernelMcpJSONValue] = [
            "type": .string("string"),
            "description": .string(description),
        ]
        if let minLength { dict["minLength"] = .from(minLength) }
        if let maxLength { dict["maxLength"] = .from(maxLength) }
        return .object(dict)
    }

    private static func enumProperty(_ values: [String], description: String) -> UnkernelMcpJSONValue {
        .object([
            "type": .string("string"),
            "enum": .array(values.map(UnkernelMcpJSONValue.string)),
            "description": .string(description),
        ])
    }

    private static func intProperty(
        min: Int? = nil,
        max: Int? = nil,
        description: String
    ) -> UnkernelMcpJSONValue {
        var dict: [String: UnkernelMcpJSONValue] = [
            "type": .string("integer"),
            "description": .string(description),
        ]
        if let min { dict["minimum"] = .from(min) }
        if let max { dict["maximum"] = .from(max) }
        return .object(dict)
    }

    private static func boolProperty(description: String) -> UnkernelMcpJSONValue {
        .object([
            "type": .string("boolean"),
            "description": .string(description),
        ])
    }
}
