import Foundation
import UniformTypeIdentifiers

// Instant share, the extension's side (CONTRACT-SHARE-QUICK.md section 9; the engine and its transports are
// in `Background/InstantSave.swift`). The share extension calls `InstantShare.run` as early as it can: it
// reads the link, queues the save, tells the owner with a quiet local notification and returns. Nothing in
// here shows a view or waits for the save.

/// What was shared, as far as the instant path cares.
enum InstantIntake: Sendable, Equatable {
    case link(URL)
    /// Photos or videos and no link: they upload from the share sheet (CONTRACT-SHARE-QUICK.md section 10).
    case media
    case none
}

extension ShareInbox {
    /// The first link in what the host shared: a URL attachment, a URL in text, the item's own text. A link
    /// wins over a photo or a movie file (saving the link server-side is the point). Nothing is copied or loaded
    /// beyond the link itself.
    static func loadLinkOnly(_ items: [NSExtensionItem]) async -> InstantIntake {
        let providers = items.flatMap { $0.attachments ?? [] }
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
            if let link = await loadURL(provider), LinkInfo(link) != nil { return .link(link) }
        }
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier)
            || provider.hasItemConformingToTypeIdentifier(UTType.text.identifier) {
            if let string = await loadString(provider), let link = StreamAddress.extractSharedURL(from: string) {
                return .link(link)
            }
        }
        for item in items {
            for string in [item.attributedContentText?.string, item.attributedTitle?.string] {
                if let string, let link = StreamAddress.extractSharedURL(from: string) { return .link(link) }
            }
        }
        if !mediaProviders(items).isEmpty { return .media }
        return .none
    }
}

/// Live-stream classification for a link shared into the iOS Share Extension, paired with
/// Capystore's currently playing streams so the sheet knows whether "Add to Stream" applies.
public struct SharedStreamMatch: Sendable, Equatable {
    public let url: URL
    public let kind: SharedStreamKind
    public let activeChannels: [String]

    public init(url: URL, kind: SharedStreamKind, activeChannels: [String]) {
        self.url = url
        self.kind = kind
        self.activeChannels = activeChannels
    }

    public var address: StreamAddress { kind.address }
    public var vodAddress: TwitchVODAddress? { kind.vodAddress }
    public var isVOD: Bool { kind.isVOD }

    /// True when 1...(maxSimultaneousStreams - 1) streams are playing in Capystore and don't already include this channel.
    /// VODs never offer "Add to Stream" (they open in the dedicated VOD player or save to library).
    public var canAddToStream: Bool {
        guard !kind.isVOD else { return false }
        return !activeChannels.isEmpty
            && activeChannels.count < PaneItem.maxSimultaneousStreams
            && !activeChannels.contains(address.canonicalKey)
    }

    /// Unambiguous live stream with no other stream available to add alongside -> open directly in Capystore.
    /// Ambiguous YouTube links and Twitch VODs always present the two-choice card ("Watch" vs "Save to Library").
    public var shouldAutoOpen: Bool {
        kind.isLive && !canAddToStream
    }

    /// Deep link opening or adding this stream/VOD in Capystore.
    public func watchURL(mode: WatchDeepLinkMode) -> URL {
        if let vod = kind.vodAddress {
            return WatchDeepLink.url(for: vod)
        }
        return WatchDeepLink.url(for: address, mode: mode)
    }
}

extension InstantShare {
    /// Classifies `url` as a shared live stream (or ambiguous YouTube video/live link) against active stream presence.
    public static func matchSharedStream(
        url: URL,
        defaults: UserDefaults? = nil,
        now: Date = Date()
    ) -> SharedStreamMatch? {
        guard let kind = StreamAddress.classifySharedURL(url) else { return nil }
        let active = ActiveStreamPresence.current(defaults: defaults, now: now)
        return SharedStreamMatch(url: url, kind: kind, activeChannels: active)
    }

    /// Inspects Share Extension `inputItems` for a Twitch, Kick, or YouTube live-stream link before queueing a save.
    /// Returns `nil` for non-stream URLs, clips, VODs, YouTube Shorts, playlists, and media files.
    @MainActor
    public static func detectSharedStream(
        inputItems: [NSExtensionItem],
        defaults: UserDefaults? = nil,
        now: Date = Date()
    ) async -> SharedStreamMatch? {
        guard case .link(let url) = await ShareInbox.loadLinkOnly(inputItems) else { return nil }
        return matchSharedStream(url: url, defaults: defaults, now: now)
    }
    /// Whether a link could be a post of several items, decided by its shape alone (no network): the share sheet asks the
    /// server what a link is only when this is true. A reel, a video, a plain media file can never be a gallery, so they
    /// go straight to today's instant save: no resolve, no "checking" sheet, no 8 s wait, and the server resolves once.
    ///
    /// Only these are looked into: Instagram `/p/` (and any Instagram shape that is not a reel, `/reels/` or `/tv/`),
    /// X / Twitter statuses (a `/video/<n>` suffix says which video, so that one is a single file), TikTok `/photo/`
    /// (a `/video/` link is a video; a short link is unknown), and every host that is not named here.
    public static func mayBeGallery(_ link: URL) -> Bool {
        let host = (link.host(percentEncoded: false) ?? "").lowercased()
        func on(_ domain: String) -> Bool { host == domain || host.hasSuffix("." + domain) }
        let parts = link.pathComponents.filter { $0 != "/" && !$0.isEmpty }.map { $0.lowercased() }
        // a plain media file: a video, audio or one image (its own extension, a query does not count)
        let file = (link.path as NSString).pathExtension.lowercased()
        let media: Set<String> = [
            "mp4", "mov", "m4v", "webm", "mkv", "avi", "mpg", "mpeg", "3gp", "mp3", "m4a", "aac", "wav", "flac", "ogg", "opus",
            "gif", "jpg", "jpeg", "png", "webp", "heic", "heif", "avif",
        ]
        if media.contains(file) { return false }
        if on("instagram.com") || on("instagr.am") {
            return !parts.contains { ["reel", "reels", "tv"].contains($0) }
        }
        if on("youtube.com") || on("youtu.be") || on("youtube-nocookie.com") { return false }
        if on("tiktok.com") {
            return !parts.contains("video")
        }
        if on("x.com") || on("twitter.com") || on("fxtwitter.com") || on("vxtwitter.com") {
            guard let status = parts.firstIndex(where: { $0 == "status" || $0 == "statuses" }) else { return true }
            // `/status/<id>/video/<n>`: one video of the post
            return !parts.dropFirst(status + 2).contains("video")
        }
        return true
    }

    /// What the extension does with what was shared (the extension's entry point, called from `viewDidLoad`).
    public enum Start: Sendable {
        /// A link: the flow asks the server what it is. One item is saved and the extension closes without showing
        /// anything; a gallery gets the compact sheet (`ShareGalleryFlow`).
        case flow(ShareGalleryFlow)
        /// Photos or videos: their uploads are with the system (CONTRACT-SHARE-QUICK.md section 10); the extension closes without showing anything.
        case uploaded(count: Int)
        /// Anything the instant path cannot do (a file on a build with no app group): the caller builds the full sheet.
        case needsSheet
        /// Nothing could be queued: the caller shows its one-line card.
        case failed(Failure)
    }

    /// What `run` and `start` share: the link, the settings and a client for this process's key.
    private struct Prepared {
        /// nil: photos or videos (`ShareInbox.mediaProviders`), no link.
        var link: LinkInfo?
        var settings: Settings
        var client: HTTPCobaltClient
    }

    @MainActor
    private static func prepare(inputItems: [NSExtensionItem]) async -> Either<Prepared, Result> {
        let intake = await ShareInbox.loadLinkOnly(inputItems)
        let link: LinkInfo?
        switch intake {
        case .media: link = nil
        case .none:
            Telemetry.log(.info, .share, "share instant", data: ["result": "no-link"])
            return .right(.failed(.noLink))
        case .link(let url):
            guard let info = LinkInfo(url) else { return .right(.failed(.noLink)) }
            link = info
        }
        let settings = Settings.shared()
        let server = settings.serverURL
        let keychain = settings.keychain
        // No key this process can read (a build whose keychain group did not survive a re-sign): say so now
        // instead of queueing a request the server will refuse.
        guard Settings.apiKey(in: keychain, forServer: server) != nil else {
            Telemetry.log(.info, .share, "share instant", data: ["result": "no-key", "root": .string(AppGroup.location.kind.rawValue)])
            return .right(.failed(.noKey))
        }
        let client = HTTPCobaltClient(baseURL: server, apiKey: { Settings.apiKey(in: keychain, forServer: server) })
        return .left(Prepared(link: link, settings: settings, client: client))
    }

    private enum Either<L, R> {
        case left(L), right(R)
    }

    /// The extension's whole path for a link (CONTRACT-GALLERY.md 1.12): the flow is started and returned. Photos and
    /// videos shared without a link upload at once (`.uploaded`, CONTRACT-SHARE-QUICK.md section 10); no key or no link is
    /// `.failed`.
    @MainActor
    public static func start(inputItems: [NSExtensionItem]) async -> Start {
        switch await prepare(inputItems: inputItems) {
        case .right(.needsSheet): return .needsSheet
        case .right(.failed(let failure)): return .failed(failure)
        case .right(.saved): return .needsSheet
        case .left(let prepared):
            guard let link = prepared.link else {
                return await upload(ShareInbox.mediaProviders(inputItems), settings: prepared.settings, client: prepared.client)
            }
            let flow = ShareGalleryFlow.live(link: link, client: prepared.client, settings: prepared.settings)
            flow.begin()
            return .flow(flow)
        }
    }

    /// The whole instant path for what the host shared, with no gallery sheet: the link is saved at once, whatever it
    /// is (what the owner's `show the full share sheet`-less 1.13 did). Kept for the debug harness and the tests.
    ///
    /// - `.saved`: the save is queued; the caller completes the request at once.
    /// - `.needsSheet`: a file; the caller builds the full sheet.
    /// - `.failed`: nothing could be queued; the caller shows its one-line card.
    @MainActor
    public static func run(inputItems: [NSExtensionItem]) async -> Result {
        let started = Date()
        let prepared: Prepared
        switch await prepare(inputItems: inputItems) {
        case .right(let result): return result
        case .left(let value): prepared = value
        }
        guard let link = prepared.link else { return .needsSheet }
        let settings = prepared.settings, client = prepared.client
        let transport = URLSessionSaveTransport.current
        var engine = InstantShareEngine(transport: transport, directory: AppGroup.directory("Saves"))
        engine.makePublic = settings.newSavesPublic
        engine.ytdlp = settings.saveWithYtdlp
        let job = UUID()
        let label = InstantShareEngine.label(for: link)
        // The notification is a local write; it runs beside the request, never in front of it.
        async let notified: Void = Notifications.postInstantSaving(job: job, label: label)
        let result = await engine.enqueue(link: link, client: client, job: job)
        await notified
        if case .failed = result { Notifications.removeInstantSaving(job: job) }
        Telemetry.log(.info, .share, "share instant", data: [
            "result": .string(Self.name(of: result)), "background": .bool(transport.background),
            "ms": .int(Int(Date().timeIntervalSince(started) * 1000)), "root": .string(AppGroup.location.kind.rawValue),
        ])
        return result
    }

    private static func name(of result: Result) -> String {
        switch result {
        case .saved: return "saved"
        case .needsSheet: return "needs-sheet"
        case .failed(let f): return "failed-\(f)"
        }
    }
}
