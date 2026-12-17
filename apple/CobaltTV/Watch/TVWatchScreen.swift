import CobaltKit
import SwiftUI

// Apple TV Stream Lobby: browse live followed Twitch channels, favorites, recents, or open any Twitch / Kick /
// YouTube Live channel. Supports 1-click single watch OR staging 2-4 channels to watch together with merged chat
// and full 7TV / BTTV / FFZ / Twitch emotes.

struct TVWatchScreen: View {
    let appModel: AppModel
    let streamHost: TVStreamHost
    let isSignedIn: Bool
    let onOpenAccount: () -> Void
    @Binding var isWatchingFullscreen: Bool

    @State private var stagedChannels: [String] = []
    @State private var manualChannelText = ""
    @State private var showManualEntry = false
    @State private var manualError: String?

    private var store: TwitchStore { appModel.twitch }

    var body: some View {
        ZStack {
            TVColor.bg.ignoresSafeArea()

            if isWatchingFullscreen && !streamHost.activeChannels.isEmpty {
                TVWatchStageView(
                    appModel: appModel,
                    host: streamHost,
                    onClose: {
                        isWatchingFullscreen = false
                    }
                )
            } else {
                lobbyContent
            }
        }
        .task {
            if isSignedIn {
                await store.load(force: false)
            }
        }
        .onChange(of: isSignedIn) { _, signedIn in
            if signedIn {
                Task { await store.load(force: true) }
            }
        }
        .sheet(isPresented: $showManualEntry) {
            manualEntrySheet
        }
    }

    // MARK: - Lobby

    private var lobbyContent: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 44) {
                headerBar

                if !stagedChannels.isEmpty {
                    multiStreamTray
                }

                if isSignedIn {
                    followingSection
                } else {
                    guestBanner
                }

                if !store.favorites.isEmpty {
                    quickShelf(
                        title: "FAVORITES",
                        channels: store.favorites.map(\.channel)
                    )
                }

                if !store.recents.isEmpty {
                    quickShelf(
                        title: "RECENTLY WATCHED",
                        channels: store.recents
                    )
                }
            }
            .padding(.horizontal, 72)
            .padding(.top, 36)
            .padding(.bottom, 80)
        }
    }

    private var headerBar: some View {
        HStack(spacing: 20) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Watch Together")
                    .font(TVFont.mono(42, weight: .semibold))
                    .foregroundStyle(TVColor.text)
                Text("1–4 live streams · merged read-only chat · 7TV & Twitch emotes")
                    .font(TVFont.mono(20))
                    .foregroundStyle(TVColor.caption)
            }

            Spacer()

            Button {
                showManualEntry = true
            } label: {
                Label("Open Channel", systemImage: "magnifyingglass")
                    .font(TVFont.mono(21, weight: .semibold))
                    .padding(.horizontal, 26)
                    .padding(.vertical, 14)
            }
            .buttonStyle(.borderedProminent)
            .tint(TVColor.focus)

            if isSignedIn {
                Button {
                    Task { await store.load(force: true) }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                        .font(TVFont.mono(21, weight: .medium))
                        .padding(.horizontal, 24)
                        .padding(.vertical, 14)
                }
                .buttonStyle(.bordered)
            }
        }
    }

    // MARK: - Multi-Stream Staging Tray

    private var multiStreamTray: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 16) {
                Text("MULTI-STREAM QUEUE (\(stagedChannels.count) / \(TVStreamHost.maxStreams))")
                    .font(TVFont.mono(20, weight: .semibold))
                    .foregroundStyle(TVColor.focus)
                Spacer()
                Button {
                    launch(channels: stagedChannels)
                } label: {
                    Label(
                        stagedChannels.count == 1
                            ? "Watch Now"
                            : "Watch \(stagedChannels.count) Streams + Merged Chat",
                        systemImage: "play.tv.fill"
                    )
                    .font(TVFont.mono(21, weight: .semibold))
                    .padding(.horizontal, 28)
                    .padding(.vertical, 14)
                }
                .buttonStyle(.borderedProminent)
                .tint(TVColor.twitch)

                Button {
                    stagedChannels.removeAll()
                } label: {
                    Label("Clear", systemImage: "trash")
                        .font(TVFont.mono(19, weight: .medium))
                        .padding(.horizontal, 20)
                        .padding(.vertical, 14)
                }
                .buttonStyle(.bordered)
            }

            HStack(spacing: 14) {
                ForEach(Array(stagedChannels.enumerated()), id: \.element) { idx, ch in
                    let slot = TwitchStreamSlot(rawValue: idx) ?? .d
                    let accent = TVColor.slotAccent(slot)
                    Button {
                        stagedChannels.removeAll { $0 == ch }
                    } label: {
                        HStack(spacing: 10) {
                            Text(slot.label)
                                .font(TVFont.mono(16, weight: .bold))
                                .foregroundStyle(.black)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(accent, in: Capsule())
                            Text(store.displayName(for: ch))
                                .font(TVFont.mono(20, weight: .semibold))
                                .foregroundStyle(TVColor.text)
                            Image(systemName: "xmark")
                                .font(.system(size: 14, weight: .bold))
                                .foregroundStyle(TVColor.caption)
                        }
                        .padding(.horizontal, 18)
                        .padding(.vertical, 12)
                        .background(TVColor.elevated, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(26)
        .background(TVColor.surface, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .strokeBorder(TVColor.twitch.opacity(0.45), lineWidth: 1.5)
        )
    }

    // MARK: - Followed Live Channels

    private var followingSection: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack {
                Text("LIVE FOLLOWING")
                    .font(TVFont.mono(22, weight: .semibold))
                    .foregroundStyle(TVColor.caption)
                if !store.following.isEmpty {
                    Text("\(store.following.count) live")
                        .font(TVFont.mono(18))
                        .foregroundStyle(TVColor.success)
                }
                Spacer()
                Text("Select a card to watch · use + Queue to merge streams")
                    .font(TVFont.mono(17))
                    .foregroundStyle(TVColor.caption)
            }

            if !store.followingLoaded {
                HStack(spacing: 16) {
                    ProgressView()
                    Text("Loading followed Twitch streams…")
                        .font(TVFont.mono(22))
                        .foregroundStyle(TVColor.caption)
                }
                .padding(.vertical, 40)
            } else if store.following.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    Text(store.session?.connected == true
                         ? "No followed channels are live right now."
                         : "Connect Twitch in Capystore Studio (iPhone/Mac) to see your followed channels here.")
                        .font(TVFont.mono(22))
                        .foregroundStyle(TVColor.caption)
                    Text("You can still watch any Twitch, Kick, or YouTube Live channel via Open Channel above.")
                        .font(TVFont.mono(19))
                        .foregroundStyle(TVColor.caption.opacity(0.8))
                }
                .padding(28)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(TVColor.surface, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            } else {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 380, maximum: 440), spacing: 32)],
                    spacing: 34
                ) {
                    ForEach(store.following) { stream in
                        streamCard(stream)
                    }
                }
            }
        }
    }

    private func streamCard(_ stream: TwitchStreamInfo) -> some View {
        let key = StreamAddress.canonicalKey(for: stream.login)
        let isQueued = stagedChannels.contains(key)
        let canQueue = isQueued || stagedChannels.count < TVStreamHost.maxStreams

        return VStack(alignment: .leading, spacing: 12) {
            Button {
                if stagedChannels.isEmpty {
                    launch(channels: [key])
                } else {
                    var combined = stagedChannels
                    if !combined.contains(key) && combined.count < TVStreamHost.maxStreams {
                        combined.append(key)
                    }
                    launch(channels: combined)
                }
            } label: {
                VStack(alignment: .leading, spacing: 12) {
                    ZStack(alignment: .topLeading) {
                        TVRemoteImage(url: stream.thumbnail, maxPixel: 560)
                            .aspectRatio(16 / 9, contentMode: .fill)
                            .clipped()

                        HStack(spacing: 8) {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(Color.red)
                                    .frame(width: 8, height: 8)
                                Text(TVFormat.viewers(stream.viewers))
                                    .font(TVFont.mono(16, weight: .semibold))
                                    .foregroundStyle(.white)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(.black.opacity(0.72), in: Capsule())

                            Spacer()

                            if isQueued {
                                Text("QUEUED")
                                    .font(TVFont.mono(15, weight: .bold))
                                    .foregroundStyle(.black)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(TVColor.twitch, in: Capsule())
                            }
                        }
                        .padding(12)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))

                    VStack(alignment: .leading, spacing: 4) {
                        Text(stream.displayName)
                            .font(TVFont.mono(23, weight: .semibold))
                            .foregroundStyle(TVColor.text)
                            .lineLimit(1)
                        if !stream.game.isEmpty {
                            Text(stream.game)
                                .font(TVFont.mono(18, weight: .medium))
                                .foregroundStyle(TVColor.twitch)
                                .lineLimit(1)
                        }
                        if !stream.title.isEmpty {
                            Text(stream.title)
                                .font(TVFont.mono(17))
                                .foregroundStyle(TVColor.caption)
                                .lineLimit(2)
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.bottom, 6)
                }
                .padding(12)
                .background(TVColor.surface, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            }
            .buttonStyle(.card)

            let isFav = store.isFavorite(key)
            HStack(spacing: 10) {
                Button {
                    toggleStage(key)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: isQueued ? "checkmark.circle.fill" : "plus.circle")
                        Text(isQueued ? "In Multi-Stream" : "Queue for Multi-Stream")
                    }
                    .font(TVFont.mono(17, weight: .medium))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .foregroundStyle(isQueued ? .black : TVColor.text)
                    .background(isQueued ? TVColor.twitch : TVColor.elevated, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(!canQueue)

                Button {
                    store.toggleFavorite(stream.login, displayName: stream.displayName, platformUserID: stream.userID)
                } label: {
                    Image(systemName: isFav ? "star.fill" : "star")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(isFav ? .yellow : TVColor.text)
                        .frame(width: 48, height: 44)
                        .background(isFav ? Color.yellow.opacity(0.18) : TVColor.elevated, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isFav ? "Unfavourite \(stream.displayName)" : "Favourite & sync 7TV emotes for \(stream.displayName)")
            }
        }
    }

    // MARK: - Quick Shelves & Guest Banner

    private func quickShelf(title: String, channels: [String]) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(title)
                .font(TVFont.mono(22, weight: .semibold))
                .foregroundStyle(TVColor.caption)

            ScrollView(.horizontal) {
                HStack(spacing: 22) {
                    ForEach(channels, id: \.self) { ch in
                        let platform = StreamAddress.platform(for: ch)
                        let isQueued = stagedChannels.contains(ch)
                        HStack(spacing: 10) {
                            Button {
                                launch(channels: [ch])
                            } label: {
                                HStack(spacing: 12) {
                                    Text(platform.badgeMark)
                                        .font(TVFont.mono(15, weight: .bold))
                                        .foregroundStyle(.black)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 4)
                                        .background(TVColor.platform(platform), in: Capsule())
                                    Text(store.displayName(for: ch))
                                        .font(TVFont.mono(21, weight: .semibold))
                                        .foregroundStyle(TVColor.text)
                                }
                                .padding(.horizontal, 22)
                                .padding(.vertical, 16)
                                .background(TVColor.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                            }
                            .buttonStyle(.card)

                            Button {
                                toggleStage(ch)
                            } label: {
                                Image(systemName: isQueued ? "checkmark" : "plus")
                                    .font(.system(size: 18, weight: .bold))
                                    .foregroundStyle(isQueued ? .black : TVColor.text)
                                    .frame(width: 48, height: 48)
                                    .background(isQueued ? TVColor.twitch : TVColor.elevated, in: Circle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(.vertical, 8)
            }
            .scrollIndicators(.hidden)
        }
    }

    private var guestBanner: some View {
        HStack(spacing: 24) {
            Image(systemName: "person.crop.circle.badge.questionmark")
                .font(.system(size: 46))
                .foregroundStyle(TVColor.twitch)
            VStack(alignment: .leading, spacing: 6) {
                Text("Sign in for your Followed Live Channels")
                    .font(TVFont.mono(24, weight: .semibold))
                    .foregroundStyle(TVColor.text)
                Text("You can already open any Twitch, Kick, or YouTube stream right now via Open Channel, or pair with QR Code for your following list.")
                    .font(TVFont.mono(19))
                    .foregroundStyle(TVColor.caption)
            }
            Spacer()
            Button {
                onOpenAccount()
            } label: {
                Label("Sign In", systemImage: "qrcode")
                    .font(TVFont.mono(20, weight: .semibold))
                    .padding(.horizontal, 26)
                    .padding(.vertical, 14)
            }
            .buttonStyle(.borderedProminent)
            .tint(TVColor.focus)
        }
        .padding(28)
        .background(TVColor.surface, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }

    // MARK: - Open Channel Sheet

    private var manualEntrySheet: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 28) {
                Text("Enter a Twitch username (e.g. caedrel), Kick slug (kick:xqc), or YouTube Live handle (yt:@lofi).")
                    .font(TVFont.mono(21))
                    .foregroundStyle(TVColor.caption)

                TextField("Channel login or stream URL…", text: $manualChannelText)
                    .font(TVFont.mono(28))

                if let manualError {
                    Text(manualError)
                        .font(TVFont.mono(19))
                        .foregroundStyle(TVColor.error)
                }

                HStack(spacing: 20) {
                    Button {
                        submitManual(watchImmediately: true)
                    } label: {
                        Label("Watch Now", systemImage: "play.fill")
                            .font(TVFont.mono(22, weight: .semibold))
                            .padding(.horizontal, 30)
                            .padding(.vertical, 14)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(TVColor.focus)

                    Button {
                        submitManual(watchImmediately: false)
                    } label: {
                        Label("Add to Multi-Stream", systemImage: "plus.rectangle.on.rectangle")
                            .font(TVFont.mono(22, weight: .medium))
                            .padding(.horizontal, 26)
                            .padding(.vertical, 14)
                    }
                    .buttonStyle(.bordered)
                }

                Spacer()
            }
            .padding(60)
            .background(TVColor.bg.ignoresSafeArea())
            .navigationTitle("Open Live Stream")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark") {
                        showManualEntry = false
                    }
                }
            }
        }
    }

    // MARK: - Actions

    private func toggleStage(_ key: String) {
        if let idx = stagedChannels.firstIndex(of: key) {
            stagedChannels.remove(at: idx)
        } else if stagedChannels.count < TVStreamHost.maxStreams {
            stagedChannels.append(key)
        }
    }

    private func launch(channels: [String]) {
        guard !channels.isEmpty else { return }
        streamHost.start(channels: channels, store: store)
        isWatchingFullscreen = true
    }

    private func submitManual(watchImmediately: Bool) {
        let raw = manualChannelText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let addr = StreamAddress.parse(raw) else {
            manualError = "Could not recognize that channel. Try a Twitch name, kick:slug, or yt:@handle."
            return
        }
        manualError = nil
        let key = addr.canonicalKey
        manualChannelText = ""
        showManualEntry = false
        if watchImmediately {
            if stagedChannels.isEmpty {
                launch(channels: [key])
            } else {
                var list = stagedChannels
                if !list.contains(key) && list.count < TVStreamHost.maxStreams {
                    list.append(key)
                }
                launch(channels: list)
            }
        } else {
            toggleStage(key)
        }
    }
}
