import Foundation

// Shared models, Bonjour TXT record encoding, deduplicator, and delivery state machine for
// "Send to Apple TV" ("Put on TV") multi-stream handoff (1–4 live channels + merged chat).
// Compiled into CobaltKit and shared across iOS, macOS, and tvOS.

public enum TVHandoffConstants {
    /// Bonjour service type advertised by Capystore on Apple TV (`CobaltTV`) and browsed by iPhone/Mac (`Cobalt`).
    public static let bonjourServiceType = "_capystore-tv._tcp"
    public static let bonjourDomain = "local."
    public static let protocolVersion = 2
    public static let maxChannels = 4
    /// Default pending handoff TTL (10 minutes) for both LAN deduplication and server-queued fallback.
    public static let defaultTTLSeconds: TimeInterval = 600
}

/// Multi-stream stage layout mode synced between iPhone/Mac and Apple TV.
public enum TVHandoffLayoutMode: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    /// 2 streams: Focus + 16:9 corner inset PiP. 3–4 streams: Hero ~73% + Side Dock.
    case spotlight = "spotlight"
    /// 2 streams: 50/50 Side-by-Side. 3 streams: 1+2 Mosaic. 4 streams: 2×2 Quad Grid.
    case grid = "grid"
    /// 2 streams: 70/30 Side-by-Side (zero overlap). 3–4 streams: 68% hero left + 32% stacked right.
    case split7030 = "split7030"
    /// 2 streams: 50/50 Stacked Top/Bottom. 3–4 streams: 60% Top Hero + 40% Bottom Horizontal Row.
    case stacked = "stacked"
    /// 2–4 streams: 74% Cinema Top Hero + 26% Bottom Companion Strip.
    case theaterStrip = "theaterStrip"

    /// Human-readable layout preset name tailored to the active stream count.
    public func label(forStreamCount count: Int) -> String {
        switch self {
        case .spotlight:
            return count == 2 ? "Focus + Inset" : "Spotlight + Dock"
        case .grid:
            switch count {
            case 2: return "50 / 50 Split"
            case 3: return "1 + 2 Mosaic"
            default: return "2 × 2 Quad"
            }
        case .split7030:
            return count == 2 ? "70 / 30 Split" : "68 / 32 Split"
        case .stacked:
            return count == 2 ? "Top / Bottom" : "Hero + Row"
        case .theaterStrip:
            return "Cinema + Strip"
        }
    }

    public var symbolName: String {
        switch self {
        case .spotlight: return "rectangle.inset.bottomright.filled"
        case .grid: return "square.grid.2x2.fill"
        case .split7030: return "rectangle.split.2x1.fill"
        case .stacked: return "rectangle.split.1x2.fill"
        case .theaterStrip: return "rectangle.topthird.inset.filled"
        }
    }

    public var next: TVHandoffLayoutMode {
        let all = Self.allCases
        guard let idx = all.firstIndex(of: self) else { return .spotlight }
        return all[(idx + 1) % all.count]
    }
}

/// Multi-stream audio routing mode synced between Apple TV and iPhone/Mac remote control.
public enum TVRemoteAudioMode: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case followFocus
    case mixAll
    case solo
    case custom
    case muted
}

/// Merged chat filter state synced with a handoff payload and live remote presence.
public enum TVHandoffChatFilter: Codable, Sendable, Equatable, Hashable {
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
    public var channelVolumes: [String: Float]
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
        channelVolumes: [String: Float] = [:],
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
        self.channelVolumes = channelVolumes
        self.senderName = senderName
        self.sentAtMs = Int64((sentAt.timeIntervalSince1970 * 1000).rounded())
    }

    private enum CodingKeys: String, CodingKey {
        case version
        case id
        case channels
        case focusedChannel
        case layoutMode
        case chatFilterChannel
        case showChat
        case audioMixAll
        case channelVolumes
        case senderName
        case sentAtMs
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? TVHandoffConstants.protocolVersion
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        channels = try c.decodeIfPresent([String].self, forKey: .channels) ?? []
        focusedChannel = try c.decodeIfPresent(String.self, forKey: .focusedChannel)
        layoutMode = try c.decodeIfPresent(TVHandoffLayoutMode.self, forKey: .layoutMode) ?? .spotlight
        chatFilterChannel = try c.decodeIfPresent(String.self, forKey: .chatFilterChannel)
        showChat = try c.decodeIfPresent(Bool.self, forKey: .showChat) ?? true
        audioMixAll = try c.decodeIfPresent(Bool.self, forKey: .audioMixAll) ?? false
        channelVolumes = try c.decodeIfPresent([String: Float].self, forKey: .channelVolumes) ?? [:]
        senderName = try c.decodeIfPresent(String.self, forKey: .senderName)
        sentAtMs = try c.decodeIfPresent(Int64.self, forKey: .sentAtMs) ?? Int64((Date().timeIntervalSince1970 * 1000).rounded())
    }

    public var chatFilter: TVHandoffChatFilter {
        TVHandoffChatFilter(channelKey: chatFilterChannel)
    }

    public var sentAt: Date {
        Date(timeIntervalSince1970: Double(sentAtMs) / 1000)
    }

    /// Returns a validated, normalized copy (canonical channel keys, deduplicated preserving order, capped at 4,
    /// focusedChannel, chatFilterChannel, and channelVolumes constrained to active channels), or `nil` if no valid channels exist.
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

        var cleanedVolumes: [String: Float] = [:]
        for (rawKey, rawVol) in channelVolumes {
            let key = StreamAddress.canonicalKey(for: rawKey)
            guard seen.contains(key), rawVol.isFinite else { continue }
            cleanedVolumes[key] = max(0, min(1, rawVol))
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
            channelVolumes: cleanedVolumes,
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
    case sevenTv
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
    public var focusedChannel: String?
    public var layoutMode: TVHandoffLayoutMode
    public var audioMode: TVRemoteAudioMode
    public var audibleChannels: [String]
    public var soloChannel: String?
    public var channelVolumes: [String: Float]
    public var isMuted: Bool
    public var isPaused: Bool
    public var showChat: Bool
    public var chatFilter: TVHandoffChatFilter
    public var wallpaper: TVWallpaperRemoteState?
    public var revision: Int

    public init(
        version: Int = TVHandoffConstants.protocolVersion,
        deviceId: String,
        deviceName: String,
        mode: TVPresenceMode,
        channels: [String] = [],
        updatedAt: Date = Date(),
        focusedChannel: String? = nil,
        layoutMode: TVHandoffLayoutMode = .spotlight,
        audioMode: TVRemoteAudioMode = .followFocus,
        audibleChannels: [String] = [],
        soloChannel: String? = nil,
        channelVolumes: [String: Float] = [:],
        isMuted: Bool = false,
        isPaused: Bool = false,
        showChat: Bool = true,
        chatFilter: TVHandoffChatFilter = .all,
        wallpaper: TVWallpaperRemoteState? = nil,
        revision: Int = 0
    ) {
        self.version = version
        self.deviceId = deviceId
        self.deviceName = deviceName
        self.mode = mode
        self.channels = Array(channels.prefix(TVHandoffConstants.maxChannels))
        self.updatedAtMs = Int64((updatedAt.timeIntervalSince1970 * 1000).rounded())
        self.focusedChannel = focusedChannel
        self.layoutMode = layoutMode
        self.audioMode = audioMode
        self.audibleChannels = Array(audibleChannels.prefix(TVHandoffConstants.maxChannels))
        self.soloChannel = soloChannel
        self.channelVolumes = channelVolumes
        self.isMuted = isMuted
        self.isPaused = isPaused
        self.showChat = showChat
        self.chatFilter = chatFilter
        self.wallpaper = wallpaper
        self.revision = revision
    }

    private enum CodingKeys: String, CodingKey {
        case version
        case deviceId
        case deviceName
        case mode
        case channels
        case updatedAtMs
        case focusedChannel
        case layoutMode
        case audioMode
        case audibleChannels
        case soloChannel
        case channelVolumes
        case isMuted
        case isPaused
        case showChat
        case chatFilter
        case wallpaper
        case revision
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? TVHandoffConstants.protocolVersion
        deviceId = try c.decode(String.self, forKey: .deviceId)
        deviceName = try c.decode(String.self, forKey: .deviceName)
        mode = try c.decodeIfPresent(TVPresenceMode.self, forKey: .mode) ?? .wallpaper
        channels = Array((try c.decodeIfPresent([String].self, forKey: .channels) ?? []).prefix(TVHandoffConstants.maxChannels))
        updatedAtMs = try c.decodeIfPresent(Int64.self, forKey: .updatedAtMs) ?? 0
        focusedChannel = try c.decodeIfPresent(String.self, forKey: .focusedChannel)
        layoutMode = try c.decodeIfPresent(TVHandoffLayoutMode.self, forKey: .layoutMode) ?? .spotlight
        audioMode = try c.decodeIfPresent(TVRemoteAudioMode.self, forKey: .audioMode) ?? .followFocus
        audibleChannels = Array((try c.decodeIfPresent([String].self, forKey: .audibleChannels) ?? []).prefix(TVHandoffConstants.maxChannels))
        soloChannel = try c.decodeIfPresent(String.self, forKey: .soloChannel)
        channelVolumes = try c.decodeIfPresent([String: Float].self, forKey: .channelVolumes) ?? [:]
        isMuted = try c.decodeIfPresent(Bool.self, forKey: .isMuted) ?? false
        isPaused = try c.decodeIfPresent(Bool.self, forKey: .isPaused) ?? false
        showChat = try c.decodeIfPresent(Bool.self, forKey: .showChat) ?? true
        chatFilter = try c.decodeIfPresent(TVHandoffChatFilter.self, forKey: .chatFilter) ?? .all
        wallpaper = try c.decodeIfPresent(TVWallpaperRemoteState.self, forKey: .wallpaper)
        revision = try c.decodeIfPresent(Int.self, forKey: .revision) ?? 0
    }

    /// Human-readable mode summary, e.g. `"Wallpaper · Ken Burns"`, `"7TV"`, `"Watch lobby"`, `"Watching xQc + 1"`.
    public func modeSummary(displayName: (String) -> String = { StreamAddress.displayLabel(for: $0) }) -> String {
        switch mode {
        case .wallpaper:
            if let wp = wallpaper {
                return wp.isPaused ? "Wallpaper · Paused" : "Wallpaper · \(wp.layout.title)"
            }
            return "Wallpaper"
        case .gallery:
            return "Gallery"
        case .sevenTv:
            return "7TV"
        case .watchLobby:
            return "Watch lobby"
        case .account:
            return "Account"
        case .watching:
            guard let first = channels.first else { return "Watch" }
            let lead = displayName(first)
            let prefix = isPaused ? "Paused ·" : "Watching"
            if channels.count <= 1 {
                return "\(prefix) \(lead)"
            }
            return "\(prefix) \(lead) + \(channels.count - 1)"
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
    public var revision: Int
    public var isPaused: Bool

    public init(
        id: String,
        serviceName: String,
        deviceName: String,
        mode: TVPresenceMode = .wallpaper,
        activeChannels: [String] = [],
        version: Int = TVHandoffConstants.protocolVersion,
        revision: Int = 0,
        isPaused: Bool = false
    ) {
        self.id = id
        self.serviceName = serviceName
        self.deviceName = deviceName
        self.mode = mode
        self.activeChannels = Array(activeChannels.prefix(TVHandoffConstants.maxChannels))
        self.version = version
        self.revision = revision
        self.isPaused = isPaused
    }

    public func presenceLine(displayName: (String) -> String = { StreamAddress.displayLabel(for: $0) }) -> String {
        let status = TVPresenceStatus(
            version: version,
            deviceId: id,
            deviceName: deviceName,
            mode: mode,
            channels: activeChannels,
            isPaused: isPaused,
            revision: revision
        )
        return "\(deviceName) · \(status.modeSummary(displayName: displayName))"
    }

    public func modeSummary(displayName: (String) -> String = { StreamAddress.displayLabel(for: $0) }) -> String {
        TVPresenceStatus(
            version: version,
            deviceId: id,
            deviceName: deviceName,
            mode: mode,
            channels: activeChannels,
            isPaused: isPaused,
            revision: revision
        ).modeSummary(displayName: displayName)
    }
}

// MARK: - Bidirectional Remote Control Commands

/// Action dispatched from iPhone/Mac to Apple TV over `POST /control`.
public enum TVRemoteControlAction: Codable, Sendable, Equatable, Hashable {
    case setPaused(Bool)
    case setLayout(TVHandoffLayoutMode)
    case focusChannel(String)
    case setAudioFollowFocus
    case setAudioMixAll
    case setMuted(Bool)
    case toggleChannelAudio(String)
    case soloChannel(String)
    case setChannelVolume(channel: String, volume: Float)
    case setChannelVolumes([String: Float])
    case setShowChat(Bool)
    case setChatFilter(TVHandoffChatFilter)
    case addChannel(String)
    case removeChannel(String)
    case jumpToLive
    case stopAll
    case wallpaper(TVWallpaperRemoteAction)
    case switchMode(TVPresenceMode)
}

/// Envelope sent from iPhone/Mac to Apple TV (`POST /control`).
public struct TVRemoteControlCommand: Codable, Sendable, Equatable, Hashable {
    public var id: String
    public var version: Int
    public var action: TVRemoteControlAction
    public var senderName: String?
    public var sentAtMs: Int64

    public init(
        id: String = UUID().uuidString,
        version: Int = TVHandoffConstants.protocolVersion,
        action: TVRemoteControlAction,
        senderName: String? = nil,
        sentAt: Date = Date()
    ) {
        self.id = id
        self.version = version
        self.action = action
        self.senderName = senderName
        self.sentAtMs = Int64((sentAt.timeIntervalSince1970 * 1000).rounded())
    }

    public func encodeJSON() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }

    public static func decodeJSON(_ data: Data) throws -> TVRemoteControlCommand {
        try JSONDecoder().decode(TVRemoteControlCommand.self, from: data)
    }
}

/// Authoritative acknowledgment returned by Apple TV after applying a remote control command.
public struct TVRemoteControlAck: Codable, Sendable, Equatable, Hashable {
    public var ok: Bool
    public var status: TVPresenceStatus

    public init(ok: Bool = true, status: TVPresenceStatus) {
        self.ok = ok
        self.status = status
    }
}

// MARK: - Bonjour TXT Record Codec (Zero Secrets)

/// Encodes and decodes Bonjour TXT record dictionaries for `_capystore-tv._tcp`.
/// Security invariant: publishes only protocol version, device id/name, current mode, active channel names,
/// revision counter, and pause flag; NEVER any auth tokens or secrets.
public enum TVHandoffTXTRecord {
    public static let keyVersion = "v"
    public static let keyDeviceID = "id"
    public static let keyDeviceName = "name"
    public static let keyMode = "mode"
    public static let keyChannels = "ch"
    public static let keyRevision = "rev"
    public static let keyPaused = "paused"
    public static let keyWallpaperLayout = "wlay"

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
            keyRevision: String(max(0, status.revision)),
            keyPaused: (status.mode == .wallpaper ? (status.wallpaper?.isPaused ?? status.isPaused) : status.isPaused) ? "1" : "0",
        ]
        if !chList.isEmpty {
            dict[keyChannels] = chList
        }
        if status.mode == .wallpaper, let wp = status.wallpaper {
            dict[keyWallpaperLayout] = truncateUTF8(wp.layout.rawValue, maxBytes: 24)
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
        let revision = dictionary[keyRevision].flatMap(Int.init) ?? 0
        let rawPaused = dictionary[keyPaused]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isPaused = rawPaused == "1" || rawPaused == "true"

        return TVHandoffPeer(
            id: id,
            serviceName: serviceName,
            deviceName: deviceName,
            mode: mode,
            activeChannels: channels,
            version: version,
            revision: revision,
            isPaused: isPaused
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
