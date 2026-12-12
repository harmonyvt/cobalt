import CobaltKit
import SwiftUI

// Shared 10-foot Apple TV 7TV sheets, reusable focus controls, and copy helpers:
// - `TVSevenTvAddSheet`: wraps `SevenTvAddToSetModel` with channel/set pickers and full `SevenTvNameClash` resolution.
// - `TVSevenTvUploadSheet`: wraps `SevenTvUploadModel` to upload a Capystore library item directly to 7TV.
// - `TVSevenTvEmoteInspectSheet`: large 160pt animated preview sheet with Add to Set & Save to Library actions.
// - `TVSevenTvClashSheet`: resolves `409 name_taken` (add under another alias, rename existing, or replace).

// MARK: - Copy & Formatting

enum TVSevenTvCopy {
    static func message(for error: Error) -> String {
        message(for: SevenTvError.from(error))
    }

    static func message(for error: SevenTvError) -> String {
        switch error {
        case .notLinked:
            return "No 7TV account is linked. Link your 7TV account on iPhone, Mac, or web."
        case .relink:
            return "Your 7TV session expired. Re-link your 7TV account on iPhone, Mac, or web."
        case .tokenInvalid:
            return "That 7TV token was not accepted."
        case .forbidden(let detail):
            return detail ?? "Your 7TV account does not have permission for this action."
        case .notFound:
            return "That 7TV emote or set could not be found."
        case .rateLimited:
            return "7TV is rate-limiting requests right now. Wait a moment and try again."
        case .rejected(let detail):
            return detail ?? "7TV rejected that change (set may be full or alias invalid)."
        case .nameTaken(_, let alias):
            if let alias, !alias.isEmpty {
                return "An emote named \"\(alias)\" is already in this set."
            }
            return "That name is already taken in this set."
        case .unavailable:
            return "7TV is temporarily unavailable. Try again shortly."
        case .notReady:
            return "Your Capystore server is not ready for 7TV management yet."
        case .fileNotFound:
            return "That library file could not be found on your server."
        case .fileType:
            return "7TV only accepts WebP, GIF, PNG, AVIF, and JPEG files."
        case .tooBig:
            return "That file is larger than 7TV's 7 MB upload limit."
        case .tooLarge:
            return "Image aspect ratio or dimensions exceed 7TV's limits (1:32 to 3:1, max 1000 px)."
        case .fitFailed(let detail):
            return detail ?? "The server could not resize or fit that file for 7TV."
        case .busy:
            return "Your server is busy preparing another emote. Try again in a few seconds."
        case .draftNotFound:
            return "That emote draft has expired."
        case .bad(let detail):
            return detail ?? "Invalid request sent to 7TV."
        case .off:
            return "This Capystore server does not have 7TV management enabled."
        case .offline:
            return "Could not reach your Capystore server."
        case .other:
            return "Something went wrong talking to 7TV."
        }
    }

    static func count(_ count: Int, capacity: Int?) -> String {
        if let capacity, capacity > 0 {
            return "\(count) / \(capacity)"
        }
        return "\(count) \(count == 1 ? "emote" : "emotes")"
    }

    static func sortLabel(_ sort: EmoteSort) -> String {
        switch sort {
        case .top: "Top"
        case .trendingDaily: "Trending Day"
        case .trendingWeekly: "Trending Week"
        case .trendingMonthly: "Trending Month"
        case .topDaily: "Top Day"
        case .topWeekly: "Top Week"
        case .topMonthly: "Top Month"
        case .new: "New"
        case .global: "Global"
        }
    }

    static func shapeLabel(_ shape: SevenTvEmoteShape) -> String {
        switch shape {
        case .asIs: "As Is"
        case .square: "Square 1:1"
        case .wide: "Wide 2:1"
        case .extraWide: "Extra Wide 3:1"
        }
    }

    static func sizeLabel(_ size: Int?) -> String {
        if let size { return "\(size) px" }
        return "Auto"
    }

    static func expirySummary(for account: SevenTvUser, now: Date) -> String {
        if account.status == .relink {
            return "Session expired · re-link required"
        }
        if let days = account.daysLeft(now: now) {
            if days == 0 {
                return "Linked · expires today"
            }
            return "Linked · expires in \(days) \(days == 1 ? "day" : "days")"
        }
        return "Linked"
    }

    static func formatBytes(_ bytes: Int64) -> String {
        if bytes >= 1_048_576 {
            return String(format: "%.1f MB", Double(bytes) / 1_048_576.0)
        }
        if bytes >= 1024 {
            return "\(bytes / 1024) KB"
        }
        return "\(bytes) B"
    }
}

// MARK: - Reusable 10-Foot Focus Controls

struct TVSevenTvPill: View {
    let title: String
    var symbol: String? = nil
    var active: Bool = false
    var emphasized: Bool = false
    var destructive: Bool = false
    var disabled: Bool = false
    let action: () -> Void

    @FocusState private var isFocused: Bool

    var body: some View {
        let bg: Color = if isFocused {
            destructive ? TVColor.error : .white
        } else if destructive {
            TVColor.error.opacity(0.22)
        } else if emphasized {
            TVColor.focus
        } else if active {
            TVColor.focus.opacity(0.28)
        } else {
            TVColor.surface
        }

        let fg: Color = if isFocused {
            destructive ? .white : .black
        } else if destructive {
            TVColor.error
        } else if emphasized {
            .black
        } else {
            TVColor.text
        }

        let border: Color = if isFocused {
            destructive ? TVColor.error : TVColor.focus
        } else if destructive {
            TVColor.error.opacity(0.55)
        } else if active {
            TVColor.focus.opacity(0.75)
        } else {
            Color.white.opacity(0.14)
        }

        Button(action: action) {
            HStack(spacing: 10) {
                if let symbol {
                    Image(systemName: symbol)
                        .font(.system(size: 18, weight: .semibold))
                }
                Text(title)
                    .font(TVFont.mono(19, weight: (isFocused || emphasized || active) ? .semibold : .medium))
                    .lineLimit(1)
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 13)
            .foregroundStyle(fg)
            .background(bg, in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(border, lineWidth: isFocused ? 3 : 1)
            )
            .scaleEffect(isFocused ? 1.05 : 1.0)
            .shadow(
                color: isFocused ? (destructive ? TVColor.error.opacity(0.45) : TVColor.focus.opacity(0.45)) : .clear,
                radius: 14,
                x: 0,
                y: 6
            )
            .animation(.easeOut(duration: 0.16), value: isFocused)
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .focused($isFocused)
        .disabled(disabled)
        .opacity(disabled ? 0.45 : 1)
    }
}

struct TVSevenTvTag: View {
    let text: String
    var symbol: String? = nil
    var tint: Color = TVColor.caption
    var filled: Bool = false

    var body: some View {
        HStack(spacing: 6) {
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 12, weight: .bold))
            }
            Text(text)
                .font(TVFont.mono(14, weight: .semibold))
                .lineLimit(1)
        }
        .foregroundStyle(filled ? .black : tint)
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(filled ? tint : tint.opacity(0.18), in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(filled ? Color.clear : tint.opacity(0.35), lineWidth: 1)
        )
    }
}

struct TVSevenTvFillBar: View {
    let fill: Double
    var live: Bool = false
    var height: CGFloat = 8

    var body: some View {
        GeometryReader { geo in
            let clamped = min(1, max(0, fill))
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.white.opacity(0.12))
                Capsule()
                    .fill(live ? TVColor.success : TVColor.focus)
                    .frame(width: max(clamped > 0 ? height : 0, geo.size.width * clamped))
            }
        }
        .frame(height: height)
    }
}

struct TVSevenTvStatusBanner: View {
    let text: String
    let isError: Bool

    var body: some View {
        let tint = isError ? TVColor.error : TVColor.success
        HStack(spacing: 12) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(tint)
            Text(text)
                .font(TVFont.mono(19, weight: .medium))
                .foregroundStyle(TVColor.text)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 14)
        .background(tint.opacity(0.16), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(tint.opacity(0.45), lineWidth: 1.5)
        )
    }
}

/// Pure, narrow-input 10-foot emote tile used across Search, Global, Set Detail, Owned, and Chat Emotes grids.
struct TVSevenTvEmoteTile: View {
    let title: String
    var subtitle: String? = nil
    let url: URL?
    let animated: Bool
    var emoteHeight: CGFloat = 84
    var badgeSymbol: String? = nil
    var badgeColor: Color = TVColor.success
    var trailingTag: String? = nil
    var isZeroWidth: Bool = false
    var isPending: Bool = false
    var isBusy: Bool = false
    let action: () -> Void

    @FocusState private var isFocused: Bool

    var body: some View {
        Button(action: action) {
            VStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .fill(isFocused ? TVColor.elevated : TVColor.surface)

                    if isPending && url == nil {
                        ProgressView()
                            .scaleEffect(1.1)
                    } else {
                        TVEmotePicture(url: url, animated: animated, height: emoteHeight, fixedFrame: false)
                            .frame(maxWidth: .infinity, maxHeight: emoteHeight)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 14)
                    }

                    VStack {
                        HStack(spacing: 6) {
                            if isZeroWidth {
                                Text("ZW")
                                    .font(TVFont.mono(12, weight: .bold))
                                    .foregroundStyle(TVColor.text)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(Color.black.opacity(0.68), in: Capsule())
                            } else if animated {
                                Circle()
                                    .fill(TVColor.focus)
                                    .frame(width: 8, height: 8)
                                    .padding(4)
                            }
                            Spacer()
                            if isBusy {
                                ProgressView()
                                    .scaleEffect(0.75)
                            } else if let badgeSymbol {
                                Image(systemName: badgeSymbol)
                                    .font(.system(size: 13, weight: .bold))
                                    .foregroundStyle(.black)
                                    .frame(width: 28, height: 28)
                                    .background(badgeColor, in: Circle())
                            } else if let trailingTag {
                                Text(trailingTag)
                                    .font(TVFont.mono(12, weight: .semibold))
                                    .foregroundStyle(.black)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(badgeColor, in: Capsule())
                            }
                        }
                        Spacer()
                    }
                    .padding(12)
                }
                .frame(height: emoteHeight + 48)
                .overlay(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(
                            isFocused ? TVColor.focus : Color.white.opacity(0.10),
                            lineWidth: isFocused ? 4 : 1
                        )
                )
                .shadow(
                    color: isFocused ? TVColor.focus.opacity(0.45) : .black.opacity(0.35),
                    radius: isFocused ? 20 : 8,
                    x: 0,
                    y: isFocused ? 10 : 4
                )

                VStack(spacing: 3) {
                    Text(title)
                        .font(TVFont.mono(18, weight: isFocused ? .semibold : .medium))
                        .foregroundStyle(isFocused ? .white : TVColor.text)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(TVFont.mono(14))
                            .foregroundStyle(TVColor.caption)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .padding(.horizontal, 6)
            }
            .scaleEffect(isFocused ? 1.05 : 1.0)
            .opacity(isBusy ? 0.65 : 1)
            .animation(.easeOut(duration: 0.16), value: isFocused)
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .focused($isFocused)
        .disabled(isBusy)
    }
}

// MARK: - TVSevenTvAddSheet

struct TVSevenTvAddSheet: View {
    let picker: SevenTvAddToSetModel
    var onDismiss: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var clash: SevenTvNameClash?
    @State private var clashRow: SevenTvSetRow?
    @State private var statusMessage: String?
    @State private var statusIsError = false

    private func close() {
        if let onDismiss {
            onDismiss()
        } else {
            dismiss()
        }
    }

    var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 32) {
                header
                emoteSummaryCard

                if let statusMessage {
                    TVSevenTvStatusBanner(text: statusMessage, isError: statusIsError)
                }

                if picker.channels.isEmpty {
                    Text("No editable 7TV channels are available for this emote.")
                        .font(TVFont.mono(22))
                        .foregroundStyle(TVColor.caption)
                        .padding(.vertical, 24)
                } else {
                    if picker.channels.count > 1 {
                        channelSection
                    }
                    setsSection
                }
            }
            .padding(.horizontal, 80)
            .padding(.vertical, 56)
        }
        .background(TVColor.bg.ignoresSafeArea())
        .task {
            await picker.prepare()
        }
        .onExitCommand {
            close()
        }
        .sheet(item: $clash, onDismiss: { handleClashDismissed() }) { found in
            if let row = picker.sets.first(where: { $0.id == found.setID }),
               let target = picker.setModel(for: row)
            {
                TVSevenTvClashSheet(emoteSet: target, clash: found) { resolvedName in
                    if let channel = picker.channel {
                        statusMessage = "Added \"\(resolvedName)\" to \(row.name) on \(channel.name)"
                        statusIsError = false
                    }
                }
            }
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 20) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Add to 7TV Set")
                    .font(TVFont.mono(38, weight: .semibold))
                    .foregroundStyle(TVColor.text)
                Text("Pick any channel and set you can edit — stays open so you can add to multiple sets.")
                    .font(TVFont.mono(19))
                    .foregroundStyle(TVColor.caption)
            }
            Spacer()
            TVSevenTvPill(title: "Done", symbol: "checkmark", emphasized: true) {
                close()
            }
        }
    }

    private var emoteSummaryCard: some View {
        HStack(spacing: 24) {
            ZStack {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(TVColor.elevated)
                if picker.pending {
                    ProgressView().scaleEffect(1.1)
                } else {
                    TVEmotePicture(url: picker.emote.fileURL, animated: picker.emote.animated, height: 100, fixedFrame: false)
                        .frame(maxWidth: 160, maxHeight: 108)
                        .padding(14)
                }
            }
            .frame(width: 188, height: 140)

            VStack(alignment: .leading, spacing: 10) {
                Text(picker.emote.name)
                    .font(TVFont.mono(30, weight: .semibold))
                    .foregroundStyle(TVColor.text)
                HStack(spacing: 10) {
                    TVSevenTvTag(
                        text: picker.emote.animated ? "ANIMATED" : "STATIC",
                        tint: picker.emote.animated ? TVColor.focus : TVColor.caption
                    )
                    if picker.pending {
                        TVSevenTvTag(text: "PROCESSING ON 7TV", tint: TVColor.warning)
                    }
                    if picker.isPrivate {
                        TVSevenTvTag(text: "PRIVATE · OWN CHANNEL ONLY", symbol: "lock.fill", tint: TVColor.caption)
                    }
                }
                if picker.pending {
                    Text("7TV is still processing this emote, but you can add it to a set right away.")
                        .font(TVFont.mono(17))
                        .foregroundStyle(TVColor.warning)
                }
            }
            Spacer()
        }
        .padding(24)
        .background(TVColor.surface, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .strokeBorder(Color.white.opacity(0.10), lineWidth: 1)
        )
    }

    private var channelSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("CHANNEL")
                .font(TVFont.mono(16, weight: .semibold))
                .foregroundStyle(TVColor.caption)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 14) {
                    ForEach(picker.channels) { channel in
                        TVSevenTvPill(
                            title: channel.you ? "\(channel.name) (You)" : channel.name,
                            symbol: "tv",
                            active: channel.id == picker.channelID
                        ) {
                            Task { await picker.pickChannel(channel.id) }
                        }
                    }
                }
                .padding(.vertical, 8)
                .padding(.horizontal, 4)
            }
        }
    }

    @ViewBuilder
    private var setsSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(picker.channel.map { "SETS ON \($0.name.uppercased())" } ?? "SETS")
                    .font(TVFont.mono(16, weight: .semibold))
                    .foregroundStyle(TVColor.caption)
                Spacer()
            }

            let sets = picker.sets
            switch picker.setsState {
            case .failed(let error) where sets.isEmpty:
                VStack(alignment: .leading, spacing: 16) {
                    TVSevenTvStatusBanner(text: TVSevenTvCopy.message(for: error), isError: true)
                    TVSevenTvPill(title: "Retry", symbol: "arrow.clockwise") {
                        Task { await picker.reloadSets() }
                    }
                }
            case .loading where sets.isEmpty, .idle where sets.isEmpty:
                HStack(spacing: 14) {
                    ProgressView()
                    Text("Loading sets…")
                        .font(TVFont.mono(20))
                        .foregroundStyle(TVColor.caption)
                }
                .padding(.vertical, 20)
            default:
                if sets.isEmpty {
                    Text("This channel has no emote sets yet.")
                        .font(TVFont.mono(21))
                        .foregroundStyle(TVColor.caption)
                        .padding(.vertical, 16)
                } else {
                    LazyVGrid(
                        columns: [
                            GridItem(.flexible(), spacing: 24),
                            GridItem(.flexible(), spacing: 24),
                        ],
                        spacing: 24
                    ) {
                        ForEach(sets) { row in
                            TVAddToSetRowCard(
                                row: row,
                                inSet: picker.contains(row),
                                addedAlias: picker.alias(in: row),
                                isFull: picker.isFull(row),
                                isBusy: picker.isBusy(row)
                            ) {
                                addToSet(row)
                            }
                        }
                    }
                }
            }
        }
    }

    private func addToSet(_ row: SevenTvSetRow) {
        Task {
            let outcome = await picker.add(to: row)
            switch outcome {
            case .added(let alias, let setName, let channelName):
                statusMessage = "Added \"\(alias)\" to \(setName) on \(channelName)"
                statusIsError = false
            case .alreadyIn(let setName):
                statusMessage = "Already in \(setName)"
                statusIsError = false
            case .clash(let found):
                statusMessage = nil
                clashRow = row
                clash = found
            case .failed(let error):
                statusMessage = TVSevenTvCopy.message(for: error)
                statusIsError = true
            }
        }
    }

    private func handleClashDismissed() {
        defer { clashRow = nil }
        guard let row = clashRow, let channel = picker.channel, picker.contains(row) else { return }
        statusMessage = "Added to \(row.name) on \(channel.name)"
        statusIsError = false
    }
}

private struct TVAddToSetRowCard: View {
    let row: SevenTvSetRow
    let inSet: Bool
    let addedAlias: String?
    let isFull: Bool
    let isBusy: Bool
    let action: () -> Void

    @FocusState private var isFocused: Bool

    var body: some View {
        let disabled = inSet || isFull || isBusy
        Button(action: action) {
            HStack(spacing: 18) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 10) {
                        Text(row.name)
                            .font(TVFont.mono(23, weight: .semibold))
                            .foregroundStyle(isFocused ? .white : TVColor.text)
                            .lineLimit(1)
                        if row.live {
                            TVSevenTvTag(text: "LIVE", tint: TVColor.success, filled: true)
                        }
                    }
                    HStack(spacing: 14) {
                        Text(TVSevenTvCopy.count(row.count, capacity: row.capacity))
                            .font(TVFont.mono(17))
                            .foregroundStyle(TVColor.caption)
                            .monospacedDigit()
                        if row.capacity != nil {
                            TVSevenTvFillBar(fill: row.fill, live: row.live)
                                .frame(width: 140)
                        }
                    }
                    if let addedAlias, inSet {
                        Text("Added as \(addedAlias)")
                            .font(TVFont.mono(15))
                            .foregroundStyle(TVColor.success)
                    }
                }
                Spacer(minLength: 10)
                if isBusy {
                    ProgressView()
                } else if inSet {
                    TVSevenTvTag(text: "IN SET", symbol: "checkmark", tint: TVColor.success)
                } else if isFull {
                    TVSevenTvTag(text: "FULL", tint: TVColor.warning)
                } else {
                    Image(systemName: "plus.circle.fill")
                        .font(.system(size: 32, weight: .semibold))
                        .foregroundStyle(isFocused ? TVColor.focus : TVColor.text)
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isFocused ? TVColor.elevated : TVColor.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(
                        isFocused ? TVColor.focus : (inSet ? TVColor.success.opacity(0.4) : Color.white.opacity(0.10)),
                        lineWidth: isFocused ? 4 : 1.5
                    )
            )
            .scaleEffect(isFocused ? 1.03 : 1.0)
            .shadow(color: isFocused ? TVColor.focus.opacity(0.4) : .clear, radius: 18, x: 0, y: 8)
            .opacity(isFull && !inSet ? 0.5 : 1)
            .animation(.easeOut(duration: 0.16), value: isFocused)
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .focused($isFocused)
        .disabled(disabled)
    }
}

// MARK: - TVSevenTvClashSheet

struct TVSevenTvClashSheet: View {
    let emoteSet: SevenTvSetModel
    var onResolved: ((String) -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var clash: SevenTvNameClash
    @State private var choice: Choice = .another
    @State private var newName: String
    @State private var oldName: String
    @State private var problem: String?
    @State private var working = false

    enum Choice: Hashable {
        case another, renameOld, replace
    }

    init(emoteSet: SevenTvSetModel, clash: SevenTvNameClash, onResolved: ((String) -> Void)? = nil) {
        self.emoteSet = emoteSet
        self.onResolved = onResolved
        _clash = State(initialValue: clash)
        _newName = State(initialValue: clash.suggestion)
        _oldName = State(initialValue: clash.renameSuggestion)
    }

    private var canConfirm: Bool {
        guard !working else { return false }
        switch choice {
        case .another:
            return SevenTvRule.cleanAlias(newName).map { $0 != clash.alias } ?? false
        case .renameOld:
            return clash.canRenameExisting && (SevenTvRule.cleanAlias(oldName).map { $0 != clash.alias } ?? false)
        case .replace:
            return true
        }
    }

    private var confirmTitle: String {
        switch choice {
        case .another:
            return "Add as \"\(SevenTvRule.cleanAlias(newName) ?? newName)\""
        case .renameOld:
            return "Rename Existing & Add"
        case .replace:
            return "Replace Existing Emote"
        }
    }

    var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 28) {
                HStack {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Name Clash in \(clash.setName)")
                            .font(TVFont.mono(36, weight: .semibold))
                            .foregroundStyle(TVColor.text)
                        Text("\"\(clash.alias)\" is already used by another emote in this set. Pick how to resolve it:")
                            .font(TVFont.mono(20))
                            .foregroundStyle(TVColor.caption)
                    }
                    Spacer()
                    TVSevenTvPill(title: "Cancel", symbol: "xmark", disabled: working) {
                        dismiss()
                    }
                }

                // Side-by-side comparison
                HStack(spacing: 24) {
                    clashSideCard(
                        heading: "IN SET NOW",
                        name: clash.alias,
                        url: clash.existing?.previewURL,
                        animated: clash.existing?.animated ?? false,
                        note: clash.existing == nil ? "Currently holding this name" : "Existing emote"
                    )
                    clashSideCard(
                        heading: "ADDING NOW",
                        name: clash.incoming.name,
                        url: clash.incoming.previewURL,
                        animated: clash.incoming.animated,
                        note: "New emote"
                    )
                }

                // Choice cards
                VStack(alignment: .leading, spacing: 18) {
                    choiceCard(
                        title: "Add under another alias",
                        subtitle: "Keep the existing \"\(clash.alias)\" and add this emote under a new name.",
                        selected: choice == .another
                    ) {
                        choice = .another
                    }
                    if choice == .another {
                        aliasEditor(label: "New alias (no spaces)", text: $newName)
                    }

                    if clash.canRenameExisting {
                        choiceCard(
                            title: "Rename existing emote",
                            subtitle: "Rename the existing emote first, then add the new emote as \"\(clash.alias)\".",
                            selected: choice == .renameOld
                        ) {
                            choice = .renameOld
                        }
                        if choice == .renameOld {
                            aliasEditor(label: "New alias for existing emote (no spaces)", text: $oldName)
                        }
                    }

                    choiceCard(
                        title: "Replace existing emote",
                        subtitle: "Remove the old \"\(clash.alias)\" from \(clash.setName) and swap in the new one.",
                        selected: choice == .replace
                    ) {
                        choice = .replace
                    }
                }

                if let problem {
                    TVSevenTvStatusBanner(text: problem, isError: true)
                }

                HStack(spacing: 18) {
                    TVSevenTvPill(
                        title: working ? "Saving…" : confirmTitle,
                        symbol: choice == .replace ? "arrow.triangle.2.circlepath" : "checkmark",
                        emphasized: choice != .replace,
                        destructive: choice == .replace,
                        disabled: !canConfirm
                    ) {
                        confirm()
                    }
                    TVSevenTvPill(title: "Cancel", symbol: "xmark", disabled: working) {
                        dismiss()
                    }
                }
            }
            .padding(.horizontal, 80)
            .padding(.vertical, 56)
        }
        .background(TVColor.bg.ignoresSafeArea())
        .onExitCommand {
            if !working { dismiss() }
        }
    }

    private func clashSideCard(heading: String, name: String, url: URL?, animated: Bool, note: String) -> some View {
        HStack(spacing: 18) {
            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(TVColor.elevated)
                if let url {
                    TVEmotePicture(url: url, animated: animated, height: 76)
                        .padding(10)
                } else {
                    Image(systemName: "questionmark.square.dashed")
                        .font(.system(size: 32))
                        .foregroundStyle(TVColor.caption)
                }
            }
            .frame(width: 108, height: 108)

            VStack(alignment: .leading, spacing: 6) {
                Text(heading)
                    .font(TVFont.mono(14, weight: .semibold))
                    .foregroundStyle(TVColor.caption)
                Text(name)
                    .font(TVFont.mono(24, weight: .semibold))
                    .foregroundStyle(TVColor.text)
                    .lineLimit(1)
                Text(note)
                    .font(TVFont.mono(16))
                    .foregroundStyle(TVColor.caption)
            }
            Spacer()
        }
        .padding(20)
        .frame(maxWidth: .infinity)
        .background(TVColor.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(Color.white.opacity(0.10), lineWidth: 1)
        )
    }

    private func choiceCard(title: String, subtitle: String, selected: Bool, action: @escaping () -> Void) -> some View {
        TVClashOptionButton(title: title, subtitle: subtitle, selected: selected, action: action)
    }

    private func aliasEditor(label: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(label)
                .font(TVFont.mono(16, weight: .semibold))
                .foregroundStyle(TVColor.caption)
            TextField("Alias", text: text)
                .font(TVFont.mono(24))
                .autocorrectionDisabled()
                .onSubmit { confirm() }
            if !text.wrappedValue.isEmpty && SevenTvRule.cleanAlias(text.wrappedValue) == nil {
                Text("Aliases must be 1–100 characters with no spaces.")
                    .font(TVFont.mono(16))
                    .foregroundStyle(TVColor.error)
            }
        }
        .padding(.leading, 24)
    }

    private func confirm() {
        guard canConfirm else { return }
        let picked: SevenTvClashChoice
        let finalName: String
        switch choice {
        case .another:
            picked = .addAs(newName)
            finalName = SevenTvRule.cleanAlias(newName) ?? newName
        case .renameOld:
            picked = .renameExisting(to: oldName)
            finalName = clash.alias
        case .replace:
            picked = .replace
            finalName = clash.alias
        }
        let current = clash
        problem = nil
        working = true
        Task {
            defer { working = false }
            do {
                if let next = try await emoteSet.resolve(current, picked) {
                    clash = next
                    newName = next.suggestion
                    oldName = next.renameSuggestion
                    problem = TVSevenTvCopy.message(for: SevenTvError.nameTaken(conflictEmoteID: next.existingEmoteID, alias: next.alias))
                } else {
                    onResolved?(finalName)
                    dismiss()
                }
            } catch {
                problem = TVSevenTvCopy.message(for: error)
            }
        }
    }
}

private struct TVClashOptionButton: View {
    let title: String
    let subtitle: String
    let selected: Bool
    let action: () -> Void

    @FocusState private var isFocused: Bool

    var body: some View {
        Button(action: action) {
            HStack(spacing: 16) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(selected ? TVColor.focus : TVColor.caption)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(TVFont.mono(22, weight: .semibold))
                        .foregroundStyle(isFocused ? .white : TVColor.text)
                    Text(subtitle)
                        .font(TVFont.mono(17))
                        .foregroundStyle(TVColor.caption)
                }
                Spacer()
            }
            .padding(22)
            .background(
                (selected || isFocused ? TVColor.elevated : TVColor.surface),
                in: RoundedRectangle(cornerRadius: 18, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(
                        isFocused ? TVColor.focus : (selected ? TVColor.focus.opacity(0.65) : Color.white.opacity(0.10)),
                        lineWidth: isFocused ? 4 : 1.5
                    )
            )
            .scaleEffect(isFocused ? 1.02 : 1.0)
            .animation(.easeOut(duration: 0.16), value: isFocused)
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .focused($isFocused)
    }
}

// MARK: - TVSevenTvUploadSheet

struct TVSevenTvUploadSheet: View {
    @Bindable var upload: SevenTvUploadModel
    var previewURL: URL? = nil
    var setModels: (@MainActor (String, String) -> SevenTvSetModel)? = nil
    var onDismiss: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var addToSetPicker: SevenTvAddToSetModel?

    private var isSending: Bool {
        upload.phase == .uploading
    }

    private var showsResult: Bool {
        upload.phase == .processing || upload.phase == .done
    }

    private func close() {
        if let onDismiss {
            onDismiss()
        } else {
            dismiss()
        }
    }

    var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 30) {
                header

                if showsResult {
                    resultSection
                } else {
                    formSection
                }
            }
            .padding(.horizontal, 80)
            .padding(.vertical, 56)
        }
        .background(TVColor.bg.ignoresSafeArea())
        .onDisappear {
            upload.stop()
        }
        .onExitCommand {
            if !isSending { close() }
        }
        .sheet(item: $addToSetPicker) { picker in
            TVSevenTvAddSheet(picker: picker)
        }
    }

    private var header: some View {
        HStack(spacing: 20) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 14) {
                    Text("Upload to 7TV")
                        .font(TVFont.mono(38, weight: .semibold))
                        .foregroundStyle(TVColor.text)
                    TVSevenTvTag(text: "NEW EMOTE", tint: TVColor.focus)
                }
                Text("Upload this Capystore library item as a new emote on your linked 7TV account.")
                    .font(TVFont.mono(19))
                    .foregroundStyle(TVColor.caption)
            }
            Spacer()
            TVSevenTvPill(
                title: showsResult ? "Done" : "Cancel",
                symbol: showsResult ? "checkmark" : "xmark",
                emphasized: showsResult,
                disabled: isSending
            ) {
                close()
            }
        }
    }

    private var formSection: some View {
        VStack(alignment: .leading, spacing: 26) {
            // Preview + Name row
            HStack(alignment: .top, spacing: 28) {
                ZStack {
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .fill(TVColor.surface)
                    if let previewURL {
                        TVRemoteImage(
                            url: previewURL,
                            maxPixel: 420,
                            contentMode: .fit,
                            animateIfSupported: true,
                            paused: false,
                            showPlaceholder: false
                        )
                        .padding(16)
                    } else {
                        Image(systemName: "photo")
                            .font(.system(size: 48))
                            .foregroundStyle(TVColor.caption)
                    }
                }
                .frame(width: 220, height: 220)
                .overlay(
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
                )

                VStack(alignment: .leading, spacing: 14) {
                    Text("EMOTE NAME")
                        .font(TVFont.mono(16, weight: .semibold))
                        .foregroundStyle(TVColor.caption)

                    TextField("e.g. capyDance", text: $upload.name)
                        .font(TVFont.mono(26))
                        .autocorrectionDisabled()
                        .disabled(isSending)
                        .onSubmit {
                            if upload.canUpload {
                                Task { await upload.upload() }
                            }
                        }

                    let badName = !upload.cleanName.isEmpty && !upload.nameIsValid
                    Text("1–100 characters, no spaces (letters, numbers, standard punctuation, or single emoji).")
                        .font(TVFont.mono(16))
                        .foregroundStyle(badName ? TVColor.error : TVColor.caption)

                    if let out = upload.outputPixels {
                        Text("Output sent to 7TV: \(out.width) × \(out.height) px")
                            .font(TVFont.mono(17, weight: .medium))
                            .foregroundStyle(TVColor.text)
                            .monospacedDigit()
                    }
                    if let bytes = upload.bytes {
                        Text("Source size: \(TVSevenTvCopy.formatBytes(bytes))")
                            .font(TVFont.mono(16))
                            .foregroundStyle(TVColor.caption)
                            .monospacedDigit()
                    }
                }
            }

            // Fit warnings / notes
            if upload.isTooBig {
                TVSevenTvStatusBanner(
                    text: upload.isOverBytes
                        ? "This file exceeds 7TV's 7 MB limit and cannot be resized automatically."
                        : "This file exceeds 7TV's 1000 px limit and cannot be resized automatically.",
                    isError: true
                )
            } else if upload.willShrink {
                TVSevenTvStatusBanner(
                    text: "This file is larger than 7TV's limit — your Capystore server will automatically resize it to fit.",
                    isError: false
                )
            }

            if upload.needsCrop {
                TVSevenTvStatusBanner(
                    text: "Aspect ratio is outside 7TV's 1:32–3:1 range. Pick a shape preset below to crop it.",
                    isError: true
                )
            }

            // Shape & Size chips (when fittable)
            if upload.fittable {
                VStack(alignment: .leading, spacing: 18) {
                    if upload.canPickShape {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("SHAPE")
                                .font(TVFont.mono(16, weight: .semibold))
                                .foregroundStyle(TVColor.caption)
                            HStack(spacing: 12) {
                                ForEach(SevenTvEmoteShape.allCases, id: \.self) { shape in
                                    TVSevenTvPill(
                                        title: TVSevenTvCopy.shapeLabel(shape),
                                        active: upload.shape == shape,
                                        disabled: isSending
                                    ) {
                                        upload.pickShape(shape)
                                    }
                                }
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        Text("MAX SIZE")
                            .font(TVFont.mono(16, weight: .semibold))
                            .foregroundStyle(TVColor.caption)
                        HStack(spacing: 12) {
                            ForEach(SevenTvEmoteRule.sizeChoices, id: \.self) { choice in
                                TVSevenTvPill(
                                    title: TVSevenTvCopy.sizeLabel(choice),
                                    active: upload.size == choice,
                                    disabled: isSending
                                ) {
                                    upload.size = choice
                                    upload.edit()
                                }
                            }
                        }
                    }
                }
            }

            // Options toggles
            VStack(alignment: .leading, spacing: 12) {
                Text("OPTIONS")
                    .font(TVFont.mono(16, weight: .semibold))
                    .foregroundStyle(TVColor.caption)
                HStack(spacing: 14) {
                    TVSevenTvPill(
                        title: upload.isPrivate ? "Private: On" : "Private: Off",
                        symbol: upload.isPrivate ? "lock.fill" : "lock.open",
                        active: upload.isPrivate,
                        disabled: isSending
                    ) {
                        upload.isPrivate.toggle()
                    }
                    TVSevenTvPill(
                        title: upload.zeroWidth ? "Zero-Width: On" : "Zero-Width: Off",
                        symbol: "square.stack.3d.up",
                        active: upload.zeroWidth,
                        disabled: isSending
                    ) {
                        upload.zeroWidth.toggle()
                    }
                    if !upload.channels.isEmpty {
                        TVSevenTvPill(
                            title: upload.addToSet ? "Add to Set: On" : "Add to Set: Off",
                            symbol: "plus.rectangle.on.folder",
                            active: upload.addToSet,
                            disabled: isSending
                        ) {
                            upload.addToSet.toggle()
                        }
                    }
                }
            }

            // Target set picker when addToSet is enabled
            if upload.addToSet {
                uploadTargetSetSection
            }

            if case .failed(let error) = upload.phase {
                TVSevenTvStatusBanner(text: TVSevenTvCopy.message(for: error), isError: true)
            }

            HStack(spacing: 18) {
                TVSevenTvPill(
                    title: isSending ? "Uploading to 7TV…" : "Upload to 7TV",
                    symbol: "arrow.up.circle.fill",
                    emphasized: true,
                    disabled: !upload.canUpload
                ) {
                    Task { await upload.upload() }
                }
                if isSending {
                    ProgressView()
                }
            }
        }
        .onChange(of: upload.name) { _, _ in upload.edit() }
    }

    private var uploadTargetSetSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            if upload.channels.count > 1 {
                Text("TARGET CHANNEL")
                    .font(TVFont.mono(16, weight: .semibold))
                    .foregroundStyle(TVColor.caption)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 12) {
                        ForEach(upload.channels) { ch in
                            TVSevenTvPill(
                                title: ch.name,
                                symbol: "tv",
                                active: ch.id == upload.channelID,
                                disabled: isSending
                            ) {
                                Task { await upload.pickChannel(ch.id) }
                            }
                        }
                    }
                    .padding(.vertical, 6)
                }
            }

            Text("TARGET SET")
                .font(TVFont.mono(16, weight: .semibold))
                .foregroundStyle(TVColor.caption)

            switch upload.setsState {
            case .loading, .idle:
                HStack(spacing: 12) {
                    ProgressView()
                    Text("Loading sets…")
                        .font(TVFont.mono(19))
                        .foregroundStyle(TVColor.caption)
                }
            case .failed(let error):
                TVSevenTvStatusBanner(text: TVSevenTvCopy.message(for: error), isError: true)
            case .loaded:
                if upload.sets.isEmpty {
                    Text("No sets in this channel.")
                        .font(TVFont.mono(19))
                        .foregroundStyle(TVColor.caption)
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 12) {
                            ForEach(upload.sets) { row in
                                TVSevenTvPill(
                                    title: row.live ? "\(row.name) · LIVE" : row.name,
                                    symbol: upload.setID == row.id ? "checkmark.circle.fill" : "folder",
                                    active: upload.setID == row.id,
                                    disabled: isSending
                                ) {
                                    upload.setID = row.id
                                }
                            }
                        }
                        .padding(.vertical, 6)
                    }
                }
            }
        }
        .padding(22)
        .background(TVColor.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .task {
            await upload.prepareSets()
        }
    }

    private var resultSection: some View {
        let isProcessing = upload.phase == .processing
        return VStack(alignment: .leading, spacing: 24) {
            HStack(spacing: 26) {
                ZStack {
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .fill(TVColor.surface)
                    if let emote = upload.emote, !emote.pending, let url = emote.previewURL {
                        TVEmotePicture(url: url, animated: emote.animated, height: 130)
                            .padding(16)
                    } else if let previewURL {
                        TVRemoteImage(url: previewURL, maxPixel: 360, contentMode: .fit, animateIfSupported: false)
                            .opacity(0.45)
                            .padding(16)
                            .overlay { ProgressView().scaleEffect(1.2) }
                    } else {
                        ProgressView().scaleEffect(1.3)
                    }
                }
                .frame(width: 180, height: 180)

                VStack(alignment: .leading, spacing: 10) {
                    Text(upload.result?.name ?? upload.cleanName)
                        .font(TVFont.mono(34, weight: .semibold))
                        .foregroundStyle(TVColor.text)

                    if isProcessing {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text("Processing on 7TV…")
                                .font(TVFont.mono(22, weight: .medium))
                                .foregroundStyle(TVColor.warning)
                        }
                        Text("7TV is generating emote sizes. You can add it to sets right now or close this sheet.")
                            .font(TVFont.mono(18))
                            .foregroundStyle(TVColor.caption)
                    } else if upload.timedOut {
                        TVSevenTvTag(text: "STILL PROCESSING ON 7TV", tint: TVColor.warning)
                    } else {
                        TVSevenTvTag(text: "READY ON 7TV", symbol: "checkmark", tint: TVColor.success, filled: true)
                    }

                    if let fitted = upload.result?.fitted {
                        Text("Sent as \(fitted.width)×\(fitted.height) · \(fitted.frames) \(fitted.frames == 1 ? "frame" : "frames") · \(TVSevenTvCopy.formatBytes(fitted.bytes))")
                            .font(TVFont.mono(17))
                            .foregroundStyle(TVColor.caption)
                            .monospacedDigit()
                    }
                }
                Spacer()
            }
            .padding(26)
            .background(TVColor.surface, in: RoundedRectangle(cornerRadius: 24, style: .continuous))

            if let setName = upload.addedSetName {
                TVSevenTvStatusBanner(text: "Added to \(setName)", isError: false)
            } else if upload.result?.added != nil {
                TVSevenTvStatusBanner(text: "Added to your selected 7TV set.", isError: false)
            } else if let addError = upload.result?.addError {
                TVSevenTvStatusBanner(
                    text: "Uploaded, but could not add to set: \(TVSevenTvCopy.message(for: addError))",
                    isError: true
                )
            }

            HStack(spacing: 18) {
                if upload.result != nil, !upload.channels.isEmpty {
                    TVSevenTvPill(title: "Add to Set…", symbol: "plus.rectangle.on.folder", emphasized: true) {
                        addToSetPicker = upload.addToSetPicker(setModel: setModels)
                    }
                }
                TVSevenTvPill(title: "Done", symbol: "checkmark") {
                    close()
                }
            }
        }
    }
}

// MARK: - TVSevenTvEmoteInspectSheet

/// Reusable 10-foot Emote Detail Sheet for Search hits, Global emotes, Owned emotes, and Chat emotes.
struct TVSevenTvEmoteInspectSheet: View {
    let appModel: AppModel
    let hit: EmoteHit
    let isSignedIn: Bool
    var zeroWidth: Bool = false
    var isPrivate: Bool = false
    var pending: Bool = false
    var subtitle: String? = nil
    var targetSet: (row: SevenTvSetRow, model: SevenTvSetModel)? = nil
    var setModels: (@MainActor (String, String) -> SevenTvSetModel)? = nil
    var customPicker: (() -> SevenTvAddToSetModel)? = nil
    var onDismiss: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var addToSetPicker: SevenTvAddToSetModel?
    @State private var clash: SevenTvNameClash?
    @State private var isAddingTarget = false
    @State private var isSavingLibrary = false
    @State private var savedToLibrary = false
    @State private var statusMessage: String?
    @State private var statusIsError = false

    private var canAddToAnySet: Bool {
        appModel.sevenTv.isLinked && appModel.sevenTv.channels.contains { $0.can.manageSets }
    }

    private var isInTargetSet: Bool {
        guard let targetSet else { return false }
        return targetSet.model.memberIDs.contains(hit.id)
    }

    private func close() {
        if let onDismiss {
            onDismiss()
        } else {
            dismiss()
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 32) {
            HStack {
                Text("Emote Details")
                    .font(TVFont.mono(34, weight: .semibold))
                    .foregroundStyle(TVColor.text)
                Spacer()
                TVSevenTvPill(title: "Close", symbol: "xmark") {
                    close()
                }
            }

            HStack(alignment: .center, spacing: 44) {
                // Large 160pt animated preview
                ZStack {
                    RoundedRectangle(cornerRadius: 28, style: .continuous)
                        .fill(TVColor.surface)
                    if pending {
                        ProgressView().scaleEffect(1.4)
                    } else {
                        TVEmotePicture(url: hit.fileURL, animated: hit.animated, height: 160, fixedFrame: false)
                            .frame(maxWidth: 280, maxHeight: 160)
                            .padding(24)
                    }
                }
                .frame(width: 330, height: 240)
                .overlay(
                    RoundedRectangle(cornerRadius: 28, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.12), lineWidth: 1.5)
                )

                VStack(alignment: .leading, spacing: 16) {
                    Text(hit.name)
                        .font(TVFont.mono(42, weight: .semibold))
                        .foregroundStyle(TVColor.text)
                        .lineLimit(2)

                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(TVFont.mono(20))
                            .foregroundStyle(TVColor.caption)
                    }

                    HStack(spacing: 10) {
                        TVSevenTvTag(
                            text: hit.animated ? "ANIMATED" : "STATIC",
                            tint: hit.animated ? TVColor.focus : TVColor.caption
                        )
                        if zeroWidth {
                            TVSevenTvTag(text: "ZERO-WIDTH", symbol: "square.stack.3d.up", tint: TVColor.twitch)
                        }
                        if isPrivate {
                            TVSevenTvTag(text: "PRIVATE", symbol: "lock.fill", tint: TVColor.warning)
                        }
                        if pending {
                            TVSevenTvTag(text: "PROCESSING", tint: TVColor.warning)
                        }
                        if savedToLibrary || hit.libraryID != nil {
                            TVSevenTvTag(text: "IN LIBRARY", symbol: "checkmark", tint: TVColor.success)
                        }
                    }

                    Text("7TV ID: \(hit.id)")
                        .font(TVFont.mono(16))
                        .foregroundStyle(TVColor.caption)
                }
                Spacer()
            }

            if let statusMessage {
                TVSevenTvStatusBanner(text: statusMessage, isError: statusIsError)
            }

            // Actions
            HStack(spacing: 16) {
                if let targetSet, targetSet.model.can.manageSets {
                    TVSevenTvPill(
                        title: isInTargetSet
                            ? "In \(targetSet.row.name)"
                            : (isAddingTarget ? "Adding…" : "Add to \(targetSet.row.name)"),
                        symbol: isInTargetSet ? "checkmark.circle.fill" : "plus.circle.fill",
                        active: isInTargetSet,
                        emphasized: !isInTargetSet,
                        disabled: isInTargetSet || isAddingTarget
                    ) {
                        addToTarget(targetSet)
                    }
                }

                if canAddToAnySet {
                    TVSevenTvPill(
                        title: "Add to Set…",
                        symbol: "plus.rectangle.on.folder",
                        emphasized: targetSet == nil
                    ) {
                        if let customPicker {
                            addToSetPicker = customPicker()
                        } else {
                            addToSetPicker = appModel.sevenTv.addToSetPicker(
                                emote: hit,
                                isPrivate: isPrivate,
                                pending: pending,
                                setModel: setModels
                            )
                        }
                    }
                }

                if isSignedIn && appModel.capabilities.library {
                    TVSevenTvPill(
                        title: (savedToLibrary || hit.libraryID != nil)
                            ? "Saved to Library"
                            : (isSavingLibrary ? "Saving…" : "Save to Capystore Library"),
                        symbol: (savedToLibrary || hit.libraryID != nil) ? "checkmark.circle.fill" : "square.and.arrow.down",
                        active: savedToLibrary || hit.libraryID != nil,
                        disabled: isSavingLibrary
                    ) {
                        saveToLibrary()
                    }
                }
            }

            if !canAddToAnySet {
                Text("Link your 7TV account on iPhone, Mac, or web to add emotes directly to your channel sets.")
                    .font(TVFont.mono(18))
                    .foregroundStyle(TVColor.caption)
            }

            Spacer()
        }
        .padding(.horizontal, 80)
        .padding(.vertical, 56)
        .background(TVColor.bg.ignoresSafeArea())
        .onExitCommand {
            close()
        }
        .sheet(item: $addToSetPicker) { picker in
            TVSevenTvAddSheet(picker: picker)
        }
        .sheet(item: $clash) { found in
            if let targetSet {
                TVSevenTvClashSheet(emoteSet: targetSet.model, clash: found) { resolvedName in
                    statusMessage = "Added \"\(resolvedName)\" to \(targetSet.row.name)"
                    statusIsError = false
                }
            }
        }
    }

    private func addToTarget(_ target: (row: SevenTvSetRow, model: SevenTvSetModel)) {
        guard !isAddingTarget else { return }
        isAddingTarget = true
        statusMessage = nil
        Task {
            defer { isAddingTarget = false }
            do {
                if let found = try await target.model.addChecking(hit, alias: nil) {
                    clash = found
                } else {
                    statusMessage = "Added \"\(hit.name)\" to \(target.row.name)"
                    statusIsError = false
                }
            } catch {
                statusMessage = TVSevenTvCopy.message(for: error)
                statusIsError = true
            }
        }
    }

    private func saveToLibrary() {
        guard !isSavingLibrary else { return }
        isSavingLibrary = true
        statusMessage = nil
        Task {
            defer { isSavingLibrary = false }
            do {
                _ = try await appModel.library.saveEmote(id: hit.id)
                savedToLibrary = true
                statusMessage = "Saved \"\(hit.name)\" to your Capystore library."
                statusIsError = false
            } catch {
                statusMessage = "Could not save emote to library."
                statusIsError = true
            }
        }
    }
}
