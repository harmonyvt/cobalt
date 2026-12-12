import CobaltKit
import Foundation
import Observation
#if os(iOS)
import UIKit
#endif

// Process-lifetime Apple TV multi-stream handoff controller for iPhone, iPad, and Mac (`Cobalt`).
// - Discovers online Apple TVs running `CobaltTV` over Bonjour (`_capystore-tv._tcp`) via `TVHandoffBrowser`.
// - Pushes 1–4 streams + spotlight focus + layout mode + merged chat filter in <100ms over LAN TCP.
// - Falls back cleanly to `PUT /tv/handoff` (10-minute TTL) when Apple TV's app is currently closed and the
//   user is signed in, so launching Capystore on Apple TV opens straight into those streams.
// - Registered with `AppLifecycle.shared` (`apple/ARCHITECTURE.md` rule 9); keeps all network/JSON work off main.

struct TwitchTVHandoffContext {
    let channels: [String]
    let focusedChannel: String?
    let layoutMode: TVHandoffLayoutMode
    let chatFilter: TVHandoffChatFilter
    let showChat: Bool
    let audioMixAll: Bool
    let channelDisplayNames: [String: String]
    let canUseCloudFallback: Bool
    let client: any CobaltClient
    let onPauseLocal: (() -> Void)?

    func displayName(for channel: String) -> String {
        channelDisplayNames[channel] ?? StreamAddress.displayLabel(for: channel)
    }
}

@MainActor @Observable
final class TwitchTVHandoff: LifecycleAware {
    static let shared = TwitchTVHandoff()

    private(set) var state = TVHandoffStateMachine()

    var peers: [TVHandoffPeer] { state.peers }
    var preferredPeer: TVHandoffPeer? { state.preferredPeer }
    var selectedPeerID: String? { state.selectedPeerID }
    var hasOnlineTV: Bool { state.hasOnlineTV }
    var phase: TVHandoffDeliveryPhase { state.phase }

    var isSending: Bool {
        if case .sending = state.phase { return true }
        return false
    }

    @ObservationIgnored private let browser = TVHandoffBrowser()
    @ObservationIgnored private var observerCount = 0
    @ObservationIgnored private var isInBackground = false
    @ObservationIgnored private var peerStreamTask: Task<Void, Never>?
    @ObservationIgnored private var sendTask: Task<Void, Never>?

    private init() {
        AppLifecycle.shared.register(self, order: .work)
    }

    // MARK: - Discovery Lifecycle

    func beginObserving() {
        observerCount += 1
        if observerCount == 1 {
            startPeerStreamIfNeeded()
            if !isInBackground {
                let b = browser
                Task { await b.startBrowsing() }
            }
        }
    }

    func endObserving() {
        observerCount = max(0, observerCount - 1)
        if observerCount == 0 {
            peerStreamTask?.cancel()
            peerStreamTask = nil
            let b = browser
            Task { await b.stopBrowsing() }
        }
    }

    func selectPeer(_ id: String?) {
        apply(.selectPeer(id))
    }

    func resetStatus() {
        if state.phase != .idle {
            apply(.resetStatus)
        }
    }

    // MARK: - Handoff Execution

    func send(
        context: TwitchTVHandoffContext,
        targetPeerID: String? = nil,
        forceCloudQueue: Bool = false
    ) {
        sendTask?.cancel()
        apply(.setCloudQueueAvailable(context.canUseCloudFallback))

        let rawPayload = TVHandoffPayload(
            channels: context.channels,
            focusedChannel: context.focusedChannel,
            layoutMode: context.layoutMode,
            chatFilter: context.chatFilter,
            showChat: context.showChat,
            audioMixAll: context.audioMixAll,
            senderName: Self.localDeviceName()
        )
        guard let payload = rawPayload.normalized() else {
            apply(.sendFailed("no active streams to send"))
            return
        }

        let targetPeer: TVHandoffPeer?
        if forceCloudQueue {
            targetPeer = nil
        } else if let explicitID = targetPeerID {
            targetPeer = state.peers.first(where: { $0.id == explicitID }) ?? state.preferredPeer
        } else {
            targetPeer = state.preferredPeer
        }

        let targetName = targetPeer?.deviceName ?? "Apple TV"
        apply(.beginSend(targetName: targetName))

        let b = browser
        let client = context.client
        let allowCloud = context.canUseCloudFallback
        let count = payload.channels.count

        sendTask = Task { [weak self] in
            if let peer = targetPeer {
                do {
                    let ack = try await b.send(payload, toPeerID: peer.id)
                    guard !Task.isCancelled, let self else { return }
                    let ackName = ack.deviceName.isEmpty ? peer.deviceName : ack.deviceName
                    self.apply(.lanSucceeded(targetName: ackName, channelCount: ack.appliedChannels.count, at: Date()))
                    return
                } catch {
                    guard !Task.isCancelled, let self else { return }
                    if allowCloud {
                        await self.queueInCloud(payload: payload, client: client, count: count)
                    } else {
                        self.apply(.sendFailed(error.localizedDescription))
                    }
                    return
                }
            }

            guard let self else { return }
            if allowCloud {
                await self.queueInCloud(payload: payload, client: client, count: count)
            } else {
                self.apply(.sendFailed(Copy.Twitch.appleTVOfflineNoAccount))
            }
        }
    }

    private func queueInCloud(payload: TVHandoffPayload, client: any CobaltClient, count: Int) async {
        do {
            let expiresAt = try await client.putTVHandoff(payload)
            guard !Task.isCancelled else { return }
            apply(.cloudQueued(channelCount: count, expiresAt: expiresAt))
        } catch {
            guard !Task.isCancelled else { return }
            apply(.sendFailed(error.localizedDescription))
        }
    }

    // MARK: - LifecycleAware

    func lifecycle(_ event: LifecycleEvent, snapshot: LifecycleSnapshot) {
        let b = browser
        switch event {
        case .didEnterBackground:
            isInBackground = true
            Task { await b.stopBrowsing() }
        case .becameActive:
            isInBackground = false
            if observerCount > 0 {
                startPeerStreamIfNeeded()
                Task { await b.startBrowsing() }
            }
        default:
            break
        }
    }

    // MARK: - Helpers

    private func startPeerStreamIfNeeded() {
        guard peerStreamTask == nil else { return }
        let b = browser
        peerStreamTask = Task { [weak self] in
            for await nextPeers in await b.peersStream() {
                guard let self, !Task.isCancelled else { return }
                self.apply(.peersUpdated(nextPeers))
            }
        }
    }

    private func apply(_ event: TVHandoffEvent) {
        var next = state
        next.apply(event)
        if next != state {
            state = next
        }
    }

    private static func localDeviceName() -> String {
        #if os(iOS)
        let name = UIDevice.current.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "iPhone" : name
        #else
        let name = Host.current().localizedName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? "Mac" : name
        #endif
    }
}
