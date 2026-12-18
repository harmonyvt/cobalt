import CobaltKit
import SwiftUI

// Channel VOD browser (`past broadcasts`, `highlights`, `uploads`) launched from `TwitchScreen`,
// `TwitchStreamPage` (including offline channels), or `TwitchVODPage`'s channel header.
//
// Uses `DuoAdaptiveGrid` (Rule 17 — even column counts across iPhone Duo center fold) and
// `DuoToolbarButton` (Rule 15 — icon + title on iPhone Duo vertical rail).

struct TwitchChannelVODsSheet: View {
    let model: AppModel
    let channelLogin: String
    let channelDisplayName: String
    let onSelectVOD: (TwitchVODInfo) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var selectedType: TwitchVODBroadcastType = .archive

    private var vodStore: TwitchVODStore { model.twitchVOD }
    private var state: TwitchVODStore.ChannelVideosState {
        vodStore.channelVideosState(login: channelLogin, type: selectedType)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker(Copy.TwitchVOD.pastBroadcasts, selection: $selectedType) {
                    ForEach(TwitchVODBroadcastType.allCases, id: \.self) { kind in
                        Text(Copy.TwitchVOD.broadcastType(kind)).tag(kind)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

                content
            }
            .background(CobaltColor.bg)
            .navigationTitle(Copy.TwitchVOD.channelVODsTitle(channelDisplayName))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    DuoToolbarButton(title: Copy.Twitch.close, systemImage: Symbol.Twitch.close) {
                        dismiss()
                    }
                }
                .duoVisibilityPriority(.high)
            }
            .task(id: selectedType) {
                await vodStore.bootProgress()
                await vodStore.loadChannelVideos(
                    login: channelLogin,
                    type: selectedType,
                    credentials: model.twitch.session?.credentials
                )
            }
        }
        #if os(macOS)
        .frame(minWidth: 560, minHeight: 460)
        #endif
    }

    @ViewBuilder
    private var content: some View {
        if state.isLoading && state.items.isEmpty {
            VStack(spacing: 10) {
                ProgressView()
                Text(Copy.TwitchVOD.loadingVODs)
                    .font(Font.cobalt(12.5))
                    .foregroundStyle(CobaltColor.caption)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if state.items.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: Symbol.Twitch.vod)
                    .font(.system(size: 28, weight: .light))
                    .foregroundStyle(CobaltColor.caption)
                Text(Copy.TwitchVOD.noVODs)
                    .font(Font.cobalt(13, .medium))
                    .foregroundStyle(CobaltColor.caption)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                DuoAdaptiveGrid(minItemWidth: 230, spacing: 12, rowSpacing: 12, alignment: .leading) {
                    ForEach(state.items) { vod in
                        let resume = vodStore.continueWatching.first(where: { $0.id == vod.id })
                        TwitchVODCard(vod: vod, resume: resume) {
                            onSelectVOD(vod)
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .refreshable {
                await vodStore.loadChannelVideos(
                    login: channelLogin,
                    type: selectedType,
                    credentials: model.twitch.session?.credentials,
                    force: true
                )
            }
        }
    }
}

struct TwitchVODCard: View {
    let vod: TwitchVODInfo
    let resume: TwitchVODProgressRecord?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 8) {
                ZStack(alignment: .bottomTrailing) {
                    Group {
                        if let url = vod.thumbnailURL {
                            StillImage(url: url)
                                .scaledToFill()
                        } else {
                            ZStack {
                                Color.black.opacity(0.6)
                                Image(systemName: Symbol.Twitch.vodPlay)
                                    .font(.system(size: 22))
                                    .foregroundStyle(.white.opacity(0.75))
                            }
                        }
                    }
                    .aspectRatio(16 / 9, contentMode: .fill)
                    .clipped()

                    Text(TwitchVODAddress.formatClock(vod.durationSeconds))
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .mediaGlassCapsule(interactive: false)
                        .padding(6)

                    if let resume, resume.fraction > 0.01 {
                        GeometryReader { geo in
                            VStack {
                                Spacer()
                                ZStack(alignment: .leading) {
                                    Rectangle().fill(Color.black.opacity(0.5))
                                    Rectangle()
                                        .fill(TwitchChatPalette.twitch)
                                        .frame(width: geo.size.width * CGFloat(resume.fraction))
                                }
                                .frame(height: 3.5)
                            }
                        }
                    }
                }
                .aspectRatio(16 / 9, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

                VStack(alignment: .leading, spacing: 3) {
                    Text(vod.title)
                        .font(Font.cobalt(13, .semibold))
                        .foregroundStyle(CobaltColor.text)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)

                    HStack(spacing: 6) {
                        if let resume {
                            Text(Copy.TwitchVOD.resumeAt(TwitchVODAddress.formatClock(resume.positionSeconds)))
                                .font(Font.cobalt(11, .semibold).monospacedDigit())
                                .foregroundStyle(TwitchChatPalette.twitch)
                        } else if let date = vod.createdAt {
                            Text(date, style: .relative)
                                .font(Font.cobalt(11))
                                .foregroundStyle(CobaltColor.caption)
                        }
                        if vod.viewCount > 0 {
                            Text("· \(Copy.Twitch.viewers(vod.viewCount))")
                                .font(Font.cobalt(11).monospacedDigit())
                                .foregroundStyle(CobaltColor.caption)
                        }
                    }
                    .lineLimit(1)
                }
            }
            .padding(8)
            .background(CobaltColor.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(CobaltColor.hairline, lineWidth: 0.75)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
