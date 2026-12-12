import Foundation

// Shared models, Bonjour TXT record encoding, deduplicator, and delivery state machine for
// "Send to Apple TV" ("Put on TV") multi-stream handoff (1–4 live channels + merged chat).
// Compiled into CobaltKit and shared across iOS, macOS, and tvOS.

public enum TVHandoffConstants {
    /// Bonjour service type advertised by Capystore on Apple TV (`CobaltTV`) and browsed by iPhone/Mac (`Cobalt`).
    public static let bonjourServiceType = "_capystore-tv._tcp"
    public static let bonjourDomain = "local."
    public static let protocolVersion = 1
    public static let maxChannels = 4
    /// Default pending handoff TTL (10 minutes) for both LAN deduplication and server-queued fallback.
    public static let defaultTTLSeconds: TimeInterval = 600
}

/// Multi-stream stage layout mode synced between iPhone/Mac and Apple TV.
public enum TVHandoffLayoutMode: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case spotlight
    case grid
}

/// Merged chat filter state synced with a handoff payload.
public enum TVHandoffChatFilter: Sendable, Equatable, Hashable {
    case all
    case channel(String)

    public init(channelKey: String?) {
        if let raw = channelKey {
            let key = StreamAddress.canonicalKey(for: raw)
            if !key.isEmpty {
                self = .channel(key)
                return
            }
        }
        self = .all
    }

    public init(chatFilter: TwitchChatChannelFilter) {
        switch chatFilter {
        case .all:
            self = .all
        case .channel(let login):
            self.init(channelKey: login)
        }
    }

    public var channelKey: String? {
        if case .channel(let key) = self { return key }
        return nil
    }

    public var asChatFilter: TwitchChatChannelFilter {
        switch self {
        case .all:
            return .all
        case .channel(let key):
            return .channel(key)
        }
    }
}

/// Multi-stream handoff command sent from iPhone/Mac to Apple TV over LAN or optional cloud pending queue.
public struct TVHandoffPayload: Codable, Sendable, Equatable, Hashable {
    public var version: Int
    public var id: String
    public var channels: [String]
    public var focusedChannel: String?
    public var layoutMode: TVHandoffLayoutMode
    public var chatFilterChannel: String?
    public var showChat: Bool
    public var audioMixAll: Bool
    public var senderName: String?
    public var sentAtMs: Int64

    public init(
        version: Int = TVHandoffConstants.protocolVersion,
        id: String = UUID().uuidString,
        channels: [String],
        focusedChannel: String? = nil,
        layoutMode: TVHandoffLayoutMode = .spotlight,
        chatFilter: TVHandoffChatFilter = .all,
        showChat: Bool = true,
        audioMixAll: Bool = false,
        senderName: String? = nil,
        sentAt: Date = Date()
    ) {
        self.version = version
        self.id = id
        self.channels = channels
        self.focusedChannel = focusedChannel
        self.layoutMode = layoutMode
        self.chatFilterChannel = chatFilter.channelKey
        self.showChat = showChat
        self.audioMixAll = audioMixAll
        self.senderName = senderName
        self.sentAtMs = Int64((sentAt.timeIntervalSince1970 * 1000).rounded())
    }

    public var chatFilter: TVHandoffChatFilter {
        TVHandoffChatFilter(channelKey: chatFilterChannel)
    }

    public var sentAt: Date {
        Date(timeIntervalSince1970: Double(sentAtMs) / 1000)
    }

    /// Returns a validated, normalized copy (canonical channel keys, deduplicated preserving order, capped at 4,
    /// focusedChannel and chatFilterChannel constrained to active channels), or `nil` if no valid channels exist.
    public func normalized() -> TVHandoffPayload? {
        var cleaned: [String] = []
        var seen = Set<String>()
        for raw in channels {
            let key = StreamAddress.canonicalKey(for: raw)
            guard !key.isEmpty, seen.insert(key).inserted else { continue }
            cleaned.append(key)
            if cleaned.count == TVHandoffConstants.maxChannels { break }
        }
        guard !cleaned.isEmpty else { return nil }

        let cleanedFocus: String
        if let rawFocus = focusedChannel {
            let key = StreamAddress.canonicalKey(for: rawFocus)
            cleanedFocus = seen.contains(key) ? key : cleaned[0]
        } else {
            cleanedFocus = cleaned[0]
        }

        let cleanedChatFilter: String?
        if let rawFilter = chatFilterChannel {
            let key = StreamAddress.canonicalKey(for: rawFilter)
            cleanedChatFilter = seen.contains(key) ? key : nil
        } else {
            cleanedChatFilter = nil
        }

        let trimmedSender = senderName?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .prefix(64)
        let cleanedSender = trimmedSender.flatMap { $0.isEmpty ? nil : String($0) }
        let trimmedID = id.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanedID = trimmedID.isEmpty ? UUID().uuidString : String(trimmedID.prefix(64))

        return TVHandoffPayload(
            version: max(1, version),
            id: cleanedID,
            channels: cleaned,
            focusedChannel: cleanedFocus,
            layoutMode: layoutMode,
            chatFilter: TVHandoffChatFilter(channelKey: cleanedChatFilter),
            showChat: showChat,
            audioMixAll: audioMixAll,
            senderName: cleanedSender,
            sentAt: sentAt
        )
    }

    public func isExpired(now: Date = Date(), ttl: TimeInterval = TVHandoffConstants.defaultTTLSeconds) -> Bool {
        now.timeIntervalSince(sentAt) > ttl
    }

    public func encodeJSON() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }

    public static func decodeJSON(_ data: Data) throws -> TVHandoffPayload {
        let decoded = try JSONDecoder().decode(TVHandoffPayload.self, from: data)
        guard let normalized = decoded.normalized() else {
            throw TVHandoffError.invalidPayload("no valid channels in handoff payload")
        }
        return normalized
    }
}

/// Response returned by Apple TV after accepting a LAN handoff request.
public struct TVHandoffAck: Codable, Sendable, Equatable, Hashable {
    public var ok: Bool
    public var id: String
    public var deviceName: String
    public var appliedChannels: [String]
    public var duplicate: Bool

    public init(
        ok: Bool = true,
        id: String,
        deviceName: String,
        appliedChannels: [String],
        duplicate: Bool = false
    ) {
        self.ok = ok
        self.id = id
        self.deviceName = deviceName
        self.appliedChannels = appliedChannels
        self.duplicate = duplicate
    }
}

/// Current foreground mode of the Capystore Apple TV app.
public enum TVPresenceMode: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case wallpaper
    case gallery
    case watchLobby = "lobby"
    case watching
    case account
}

/// Live presence state advertised by Apple TV over Bonjour TXT record and `GET /status`.
public struct TVPresenceStatus: Codable, Sendable, Equatable, Hashable {
    public var version: Int
    public var deviceId: String
    public var deviceName: String
    public var mode: TVPresenceMode
    public var channels: [String]
    public var updatedAtMs: Int64

    public init(
        version: Int = TVHandoffConstants.protocolVersion,
        deviceId: String,
        deviceName: String,
        mode: TVPresenceMode,
        channels: [String] = [],
        updatedAt: Date = Date()
    ) {
        self.version = version
        self.deviceId = deviceId
        self.deviceName = deviceName
        self.mode = mode
        self.channels = Array(channels.prefix(TVHandoffConstants.maxChannels))
        self.updatedAtMs = Int64((updatedAt.timeIntervalSince1970 * 1000).rounded())
    }

    /// Human-readable mode summary, e.g. `"Wallpaper"`, `"Watch lobby"`, `"Watching xQc"`, `"Watching xQc + 1"`.
    public func modeSummary(displayName: (String) -> String = { StreamAddress.displayLabel(for: $0) }) -> String {
        switch mode {
        case .wallpaper:
            return "Wallpaper"
        case .gallery:
            return "Gallery"
        case .watchLobby:
            return "Watch lobby"
        case .account:
            return "Account"
        case .watching:
            guard let first = channels.first else { return "Watch" }
            let lead = displayName(first)
            if channels.count <= 1 {
                return "Watching \(lead)"
            }
            return "Watching \(lead) + \(channels.count - 1)"
        }
    }
}

/// One discovered Apple TV running Capystore on the local network.
public struct TVHandoffPeer: Identifiable, Sendable, Equatable, Hashable {
    public var id: String
    public var serviceName: String
    public var deviceName: String
    public var mode: TVPresenceMode
    public var activeChannels: [String]
    public var version: Int

    public init(
        id: String,
        serviceName: String,
        deviceName: String,
        mode: TVPresenceMode = .wallpaper,
        activeChannels: [String] = [],
        version: Int = TVHandoffConstants.protocolVersion
    ) {
        self.id = id
        self.serviceName = serviceName
        self.deviceName = deviceName
        self.mode = mode
        self.activeChannels = Array(activeChannels.prefix(TVHandoffConstants.maxChannels))
        self.version = version
    }

    public func presenceLine(displayName: (String) -> String = { StreamAddress.displayLabel(for: $0) }) -> String {
        let status = TVPresenceStatus(
            version: version,
            deviceId: id,
            deviceName: deviceName,
            mode: mode,
            channels: activeChannels
        )
        return "\(deviceName) · \(status.modeSummary(displayName: displayName))"
    }

    public func modeSummary(displayName: (String) -> String = { StreamAddress.displayLabel(for: $0) }) -> String {
        TVPresenceStatus(
            version: version,
            deviceId: id,
            deviceName: deviceName,
            mode: mode,
            channels: activeChannels
        ).modeSummary(displayName: displayName)
    }
}

// MARK: - Bonjour TXT Record Codec (Zero Secrets)

/// Encodes and decodes Bonjour TXT record dictionaries for `_capystore-tv._tcp`.
/// Security invariant: publishes only protocol version, device id/name, current mode, and active channel names;
/// NEVER any auth tokens or secrets.
public enum TVHandoffTXTRecord {
    public static let keyVersion = "v"
    public static let keyDeviceID = "id"
    public static let keyDeviceName = "name"
    public static let keyMode = "mode"
    public static let keyChannels = "ch"

    public static func encode(_ status: TVPresenceStatus) -> [String: String] {
        let cleanID = truncateUTF8(status.deviceId.trimmingCharacters(in: .whitespacesAndNewlines), maxBytes: 32)
        let cleanName = truncateUTF8(
            status.deviceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "Apple TV"
                : status.deviceName.trimmingCharacters(in: .whitespacesAndNewlines),
            maxBytes: 48
        )
        let cleanedChannels = status.channels
            .prefix(TVHandoffConstants.maxChannels)
            .map { StreamAddress.canonicalKey(for: $0) }
            .filter { !$0.isEmpty }
        let chList = truncateUTF8(cleanedChannels.joined(separator: ","), maxBytes: 96)

        var dict: [String: String] = [
            keyVersion: String(status.version),
            keyDeviceID: cleanID,
            keyDeviceName: cleanName,
            keyMode: status.mode.rawValue,
        ]
        if !chList.isEmpty {
            dict[keyChannels] = chList
        }
        return dict
    }

    public static func decode(serviceName: String, dictionary: [String: String]) -> TVHandoffPeer {
        let version = dictionary[keyVersion].flatMap(Int.init) ?? TVHandoffConstants.protocolVersion
        let rawID = dictionary[keyDeviceID]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let id = rawID.isEmpty ? serviceName : rawID
        let rawName = dictionary[keyDeviceName]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let deviceName = rawName.isEmpty ? (serviceName.isEmpty ? "Apple TV" : serviceName) : rawName
        let mode = dictionary[keyMode].flatMap(TVPresenceMode.init(rawValue:)) ?? .wallpaper
        let channels: [String]
        if let rawCh = dictionary[keyChannels], !rawCh.isEmpty {
            channels = rawCh
                .split(separator: ",")
                .map { StreamAddress.canonicalKey(for: String($0)) }
                .filter { !$0.isEmpty }
                .prefix(TVHandoffConstants.maxChannels)
                .map { $0 }
        } else {
            channels = []
        }

        return TVHandoffPeer(
            id: id,
            serviceName: serviceName,
            deviceName: deviceName,
            mode: mode,
            activeChannels: channels,
            version: version
        )
    }

    private static func truncateUTF8(_ value: String, maxBytes: Int) -> String {
        guard value.utf8.count > maxBytes else { return value }
        var out = ""
        out.reserveCapacity(maxBytes)
        var bytes = 0
        for ch in value {
            let count = String(ch).utf8.count
            if bytes + count > maxBytes { break }
            out.append(ch)
            bytes += count
        }
        return out
    }
}

// MARK: - Handoff Delivery State Machine (iPhone / Mac)

public enum TVHandoffDeliveryPhase: Sendable, Equatable {
    case idle
    case sending(targetName: String)
    case sentLAN(targetName: String, channelCount: Int, sentAt: Date)
    case queuedCloud(channelCount: Int, expiresAt: Date)
    case failed(String)
}

public enum TVHandoffEvent: Sendable, Equatable {
    case peersUpdated([TVHandoffPeer])
    case selectPeer(String?)
    case setCloudQueueAvailable(Bool)
    case beginSend(targetName: String)
    case lanSucceeded(targetName: String, channelCount: Int, at: Date)
    case cloudQueued(channelCount: Int, expiresAt: Date)
    case sendFailed(String)
    case resetStatus
}

/// Pure, deterministic state machine for iPhone/Mac Apple TV discovery and handoff delivery.
public struct TVHandoffStateMachine: Sendable, Equatable {
    public private(set) var peers: [TVHandoffPeer] = []
    public private(set) var selectedPeerID: String?
    public private(set) var phase: TVHandoffDeliveryPhase = .idle
    public private(set) var cloudQueueAvailable: Bool = false

    public init(
        peers: [TVHandoffPeer] = [],
        selectedPeerID: String? = nil,
        phase: TVHandoffDeliveryPhase = .idle,
        cloudQueueAvailable: Bool = false
    ) {
        self.peers = Self.sorted(peers)
        self.selectedPeerID = selectedPeerID
        self.phase = phase
        self.cloudQueueAvailable = cloudQueueAvailable
    }

    public var preferredPeer: TVHandoffPeer? {
        if let id = selectedPeerID, let match = peers.first(where: { $0.id == id }) {
            return match
        }
        return peers.first
    }

    public var hasOnlineTV: Bool {
        !peers.isEmpty
    }

    public var canSendNow: Bool {
        hasOnlineTV || cloudQueueAvailable
    }

    public mutating func apply(_ event: TVHandoffEvent) {
        switch event {
        case .peersUpdated(let incoming):
            peers = Self.sorted(incoming)
            if let id = selectedPeerID, !peers.contains(where: { $0.id == id }) {
                selectedPeerID = peers.first?.id
            } else if selectedPeerID == nil {
                selectedPeerID = peers.first?.id
            }
        case .selectPeer(let id):
            if let id, peers.contains(where: { $0.id == id }) {
                selectedPeerID = id
            } else {
                selectedPeerID = peers.first?.id
            }
        case .setCloudQueueAvailable(let available):
            cloudQueueAvailable = available
        case .beginSend(let targetName):
            phase = .sending(targetName: targetName)
        case .lanSucceeded(let targetName, let channelCount, let at):
            phase = .sentLAN(targetName: targetName, channelCount: channelCount, sentAt: at)
        case .cloudQueued(let channelCount, let expiresAt):
            phase = .queuedCloud(channelCount: channelCount, expiresAt: expiresAt)
        case .sendFailed(let message):
            phase = .failed(message)
        case .resetStatus:
            phase = .idle
        }
    }

    private static func sorted(_ input: [TVHandoffPeer]) -> [TVHandoffPeer] {
        var uniqueByID: [String: TVHandoffPeer] = [:]
        for peer in input {
            uniqueByID[peer.id] = peer
        }
        return uniqueByID.values.sorted { lhs, rhs in
            let cmp = lhs.deviceName.localizedCaseInsensitiveCompare(rhs.deviceName)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            return lhs.id < rhs.id
        }
    }
}

// MARK: - Receiver Deduplicator (Apple TV)

/// Ensures an Apple TV never applies the same handoff ID twice (e.g. LAN + cloud pickup or retry)
/// and drops expired payloads.
public struct TVHandoffDeduplicator: Sendable, Equatable {
    private var appliedIDs: [String: Date] = [:]
    public let ttl: TimeInterval

    public init(ttl: TimeInterval = TVHandoffConstants.defaultTTLSeconds) {
        self.ttl = ttl
    }

    /// Returns `true` if `payload` should be applied now (valid, not expired, and not seen before)
    /// and records its ID. Returns `false` if expired or duplicate.
    public mutating func accept(_ payload: TVHandoffPayload, now: Date = Date()) -> Bool {
        prune(now: now)
        guard !payload.isExpired(now: now, ttl: ttl) else { return false }
        if appliedIDs[payload.id] != nil { return false }
        appliedIDs[payload.id] = now
        return true
    }

    public mutating func prune(now: Date = Date()) {
        appliedIDs = appliedIDs.filter { now.timeIntervalSince($0.value) <= ttl * 2 }
    }

    public func hasApplied(id: String) -> Bool {
        appliedIDs[id] != nil
    }
}

// MARK: - Errors

public enum TVHandoffError: Error, LocalizedError, Sendable, Equatable {
    case invalidPayload(String)
    case peerNotFound(String)
    case listenerFailed(String)
    case connectionFailed(String)
    case timeout
    case badResponse(Int, String?)

    public var errorDescription: String? {
        switch self {
        case .invalidPayload(let msg): return "Invalid handoff payload: \(msg)"
        case .peerNotFound(let id): return "Apple TV (\(id)) is no longer reachable on Wi-Fi."
        case .listenerFailed(let msg): return "Apple TV handoff listener failed: \(msg)"
        case .connectionFailed(let msg): return "Could not reach Apple TV: \(msg)"
        case .timeout: return "Timed out waiting for Apple TV to respond."
        case .badResponse(let code, let msg):
            if let msg, !msg.isEmpty { return "Apple TV returned \(code): \(msg)" }
            return "Apple TV returned HTTP \(code)."
        }
    }
}
