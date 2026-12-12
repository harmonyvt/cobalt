import CobaltKit
import SwiftUI

// Full-screen 10-foot Apple TV view for browsing and managing a single 7TV emote set (`SevenTvSetModel`).
// Supports in-set search filtering, pagination, making the set live, renaming the set, jumping to "+ Add Emotes",
// and clicking any emote to rename its alias, copy/add to another set, save to Capystore library, or remove from set.

struct TVSevenTvSetDetailView: View {
    let appModel: AppModel
    @Bindable var emoteSet: SevenTvSetModel
    let isSignedIn: Bool
    var setModels: (@MainActor (String, String) -> SevenTvSetModel)? = nil
    let onAddEmotes: () -> Void
    let onClose: () -> Void

    @State private var inspectedEmote: SevenTvSetItem?
    @State private var showRenameSetSheet = false
    @State private var renameSetDraft = ""
    @State private var statusMessage: String?
    @State private var statusIsError = false
    @State private var isMakingLive = false

    private static let columns: [GridItem] = Array(
        repeating: GridItem(.flexible(), spacing: 28, alignment: .top),
        count: 5
    )

    private var setName: String {
        emoteSet.info?.name ?? "7TV Set"
    }

    private var isLive: Bool {
        emoteSet.info?.live == true
    }

    var body: some View {
        ZStack {
            TVColor.bg.ignoresSafeArea()

            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 28) {
                    headerBar
                    filterBar

                    if let statusMessage {
                        TVSevenTvStatusBanner(text: statusMessage, isError: statusIsError)
                    }

                    contentSection
                }
                .padding(.horizontal, 80)
                .padding(.top, 44)
                .padding(.bottom, 90)
            }
        }
        .task(id: emoteSet.setID) {
            if emoteSet.state != .loaded {
                await emoteSet.load()
            }
        }
        .task(id: emoteSet.filter) {
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            await emoteSet.applyFilter()
        }
        .onExitCommand {
            onClose()
        }
        .sheet(item: $inspectedEmote) { item in
            TVSevenTvSetEmoteActionSheet(
                appModel: appModel,
                emoteSet: emoteSet,
                emote: item,
                isSignedIn: isSignedIn,
                setModels: setModels,
                onChanged: { message in
                    statusMessage = message
                    statusIsError = false
                }
            )
        }
        .sheet(isPresented: $showRenameSetSheet) {
            renameSetSheet
        }
    }

    // MARK: - Header & Filter

    private var headerBar: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(alignment: .center, spacing: 20) {
                TVSevenTvPill(title: "Back", symbol: "chevron.left") {
                    onClose()
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 14) {
                        Text(setName)
                            .font(TVFont.mono(40, weight: .semibold))
                            .foregroundStyle(TVColor.text)
                            .lineLimit(1)
                        if isLive {
                            TVSevenTvTag(text: "LIVE", tint: TVColor.success, filled: true)
                        }
                    }

                    HStack(spacing: 16) {
                        if let channel = emoteSet.channel {
                            Text(channel.name)
                                .font(TVFont.mono(18, weight: .medium))
                                .foregroundStyle(TVColor.focus)
                        }
                        if let info = emoteSet.info {
                            Text(TVSevenTvCopy.count(info.count, capacity: info.capacity))
                                .font(TVFont.mono(18))
                                .foregroundStyle(TVColor.caption)
                                .monospacedDigit()
                            if info.capacity != nil {
                                TVSevenTvFillBar(fill: info.summary.fill, live: info.live)
                                    .frame(width: 180)
                            }
                        }
                    }
                }

                Spacer()

                HStack(spacing: 14) {
                    if emoteSet.can.makeLive && !isLive {
                        TVSevenTvPill(
                            title: isMakingLive ? "Switching…" : "Make Live",
                            symbol: "bolt.fill",
                            disabled: isMakingLive
                        ) {
                            makeLive()
                        }
                    }

                    if emoteSet.can.manageSets {
                        TVSevenTvPill(title: "Rename Set", symbol: "pencil") {
                            renameSetDraft = setName
                            showRenameSetSheet = true
                        }
                        TVSevenTvPill(title: "+ Add Emotes", symbol: "plus", emphasized: true) {
                            onAddEmotes()
                        }
                    }
                }
            }
        }
    }

    private var filterBar: some View {
        HStack(spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(TVColor.caption)
                TextField("Filter emotes in \(setName)…", text: $emoteSet.filter)
                    .font(TVFont.mono(22))
                    .autocorrectionDisabled()
                    .onSubmit {
                        Task { await emoteSet.applyFilter() }
                    }
            }
            .frame(maxWidth: 680)

            if !emoteSet.filter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                TVSevenTvPill(title: "Clear", symbol: "xmark.circle.fill") {
                    emoteSet.filter = ""
                }
            }

            Spacer()

            TVSevenTvPill(title: "Reload", symbol: "arrow.clockwise") {
                Task { await emoteSet.load() }
            }
        }
    }

    // MARK: - Grid Content

    @ViewBuilder
    private var contentSection: some View {
        switch emoteSet.state {
        case .idle, .loading where emoteSet.all.isEmpty:
            VStack(spacing: 18) {
                ProgressView().scaleEffect(1.4)
                Text("Loading \(setName)…")
                    .font(TVFont.mono(24, weight: .medium))
                    .foregroundStyle(TVColor.caption)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 120)

        case .failed(let error) where emoteSet.all.isEmpty:
            VStack(spacing: 22) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 56, weight: .light))
                    .foregroundStyle(TVColor.warning)
                Text("Could not load \(setName)")
                    .font(TVFont.mono(28, weight: .semibold))
                    .foregroundStyle(TVColor.text)
                Text(TVSevenTvCopy.message(for: error))
                    .font(TVFont.mono(20))
                    .foregroundStyle(TVColor.caption)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 780)
                TVSevenTvPill(title: "Retry", symbol: "arrow.clockwise", emphasized: true) {
                    Task { await emoteSet.load() }
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 100)

        default:
            let items = emoteSet.emotes
            if items.isEmpty {
                VStack(spacing: 20) {
                    Image(systemName: emoteSet.isFiltered ? "magnifyingglass" : "face.smiling")
                        .font(.system(size: 58, weight: .light))
                        .foregroundStyle(TVColor.caption)
                    Text(emoteSet.isFiltered ? "No emotes match \"\(emoteSet.filter)\"" : "This set has no emotes yet")
                        .font(TVFont.mono(28, weight: .semibold))
                        .foregroundStyle(TVColor.text)
                    HStack(spacing: 16) {
                        if emoteSet.isFiltered {
                            TVSevenTvPill(title: "Clear Filter", symbol: "xmark", emphasized: true) {
                                emoteSet.filter = ""
                            }
                        } else if emoteSet.can.manageSets {
                            TVSevenTvPill(title: "+ Add Emotes", symbol: "plus", emphasized: true) {
                                onAddEmotes()
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 110)
            } else {
                if !emoteSet.can.manageSets {
                    Text("Read-only: your 7TV account does not have editor permission to modify this set.")
                        .font(TVFont.mono(18))
                        .foregroundStyle(TVColor.caption)
                }

                LazyVGrid(columns: Self.columns, spacing: 32) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        TVSevenTvEmoteTile(
                            title: item.alias,
                            subtitle: item.renamed ? "was \(item.name)" : nil,
                            url: item.previewURL,
                            animated: item.animated,
                            emoteHeight: 84,
                            isBusy: emoteSet.busy.contains(item.emoteID)
                        ) {
                            inspectedEmote = item
                        }
                        .onAppear {
                            if index >= items.count - 10, emoteSet.hasMore, !emoteSet.loadingMore {
                                Task { await emoteSet.loadMore() }
                            }
                        }
                    }
                }

                if emoteSet.hasMore {
                    HStack {
                        Spacer()
                        if emoteSet.loadingMore {
                            ProgressView()
                                .scaleEffect(1.2)
                                .padding(.vertical, 16)
                        } else {
                            TVSevenTvPill(title: "Load More", symbol: "arrow.down.circle") {
                                Task { await emoteSet.loadMore() }
                            }
                        }
                        Spacer()
                    }
                    .padding(.top, 16)
                }
            }
        }
    }

    // MARK: - Rename Set Sheet

    private var renameSetSheet: some View {
        let validName = SevenTvRule.cleanSetName(renameSetDraft) != nil
        return VStack(alignment: .leading, spacing: 28) {
            Text("Rename 7TV Set")
                .font(TVFont.mono(36, weight: .semibold))
                .foregroundStyle(TVColor.text)
            Text("Enter a new name for \"\(setName)\" (1–100 characters).")
                .font(TVFont.mono(20))
                .foregroundStyle(TVColor.caption)

            TextField("Set name", text: $renameSetDraft)
                .font(TVFont.mono(26))
                .onSubmit {
                    if validName { commitRenameSet() }
                }

            HStack(spacing: 18) {
                TVSevenTvPill(
                    title: "Save Name",
                    symbol: "checkmark",
                    emphasized: true,
                    disabled: !validName
                ) {
                    commitRenameSet()
                }
                TVSevenTvPill(title: "Cancel", symbol: "xmark") {
                    showRenameSetSheet = false
                }
            }
            Spacer()
        }
        .padding(80)
        .background(TVColor.bg.ignoresSafeArea())
        .onExitCommand {
            showRenameSetSheet = false
        }
    }

    // MARK: - Actions

    private func makeLive() {
        guard !isMakingLive else { return }
        isMakingLive = true
        statusMessage = nil
        Task {
            defer { isMakingLive = false }
            do {
                try await emoteSet.makeLive()
                statusMessage = "\"\(setName)\" is now live."
                statusIsError = false
            } catch {
                statusMessage = TVSevenTvCopy.message(for: error)
                statusIsError = true
            }
        }
    }

    private func commitRenameSet() {
        let next = renameSetDraft
        showRenameSetSheet = false
        Task {
            do {
                try await emoteSet.renameSet(next)
                statusMessage = "Renamed set to \"\(emoteSet.info?.name ?? next)\"."
                statusIsError = false
            } catch {
                statusMessage = TVSevenTvCopy.message(for: error)
                statusIsError = true
            }
        }
    }
}

// MARK: - Single Set Emote Action Sheet

private struct TVSevenTvSetEmoteActionSheet: View {
    let appModel: AppModel
    let emoteSet: SevenTvSetModel
    let emote: SevenTvSetItem
    let isSignedIn: Bool
    var setModels: (@MainActor (String, String) -> SevenTvSetModel)? = nil
    let onChanged: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var aliasDraft: String
    @State private var isRenaming = false
    @State private var isRemoving = false
    @State private var confirmingRemove = false
    @State private var isSavingLibrary = false
    @State private var savedToLibrary = false
    @State private var addToSetPicker: SevenTvAddToSetModel?
    @State private var problem: String?
    @State private var note: String?

    init(
        appModel: AppModel,
        emoteSet: SevenTvSetModel,
        emote: SevenTvSetItem,
        isSignedIn: Bool,
        setModels: (@MainActor (String, String) -> SevenTvSetModel)? = nil,
        onChanged: @escaping (String) -> Void
    ) {
        self.appModel = appModel
        self.emoteSet = emoteSet
        self.emote = emote
        self.isSignedIn = isSignedIn
        self.setModels = setModels
        self.onChanged = onChanged
        _aliasDraft = State(initialValue: emote.alias)
    }

    private var currentItem: SevenTvSetItem {
        emoteSet.all.first { $0.emoteID == emote.emoteID && $0.id == emote.id }
            ?? emoteSet.all.first { $0.emoteID == emote.emoteID }
            ?? emote
    }

    private var canEdit: Bool {
        emoteSet.can.manageSets
    }

    private var canSaveAlias: Bool {
        guard canEdit, !isRenaming, !isRemoving,
              let clean = SevenTvRule.cleanAlias(aliasDraft)
        else { return false }
        return clean != currentItem.alias
    }

    private var canAddToAnotherSet: Bool {
        appModel.sevenTv.isLinked && appModel.sevenTv.channels.contains { $0.can.manageSets }
    }

    var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 30) {
                HStack {
                    Text("Set Emote")
                        .font(TVFont.mono(34, weight: .semibold))
                        .foregroundStyle(TVColor.text)
                    Spacer()
                    TVSevenTvPill(title: "Close", symbol: "xmark") {
                        dismiss()
                    }
                }

                // Hero preview + metadata
                HStack(alignment: .center, spacing: 40) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 28, style: .continuous)
                            .fill(TVColor.surface)
                        TVEmotePicture(
                            url: currentItem.fileURL ?? currentItem.previewURL,
                            animated: currentItem.animated,
                            height: 160,
                            fixedFrame: false
                        )
                        .frame(maxWidth: 280, maxHeight: 160)
                        .padding(24)
                    }
                    .frame(width: 330, height: 240)
                    .overlay(
                        RoundedRectangle(cornerRadius: 28, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.12), lineWidth: 1.5)
                    )

                    VStack(alignment: .leading, spacing: 14) {
                        Text(currentItem.alias)
                            .font(TVFont.mono(42, weight: .semibold))
                            .foregroundStyle(TVColor.text)
                            .lineLimit(2)

                        if currentItem.renamed {
                            Text("Original 7TV name: \(currentItem.name)")
                                .font(TVFont.mono(20))
                                .foregroundStyle(TVColor.caption)
                        }

                        HStack(spacing: 10) {
                            TVSevenTvTag(
                                text: currentItem.animated ? "ANIMATED" : "STATIC",
                                tint: currentItem.animated ? TVColor.focus : TVColor.caption
                            )
                            if let setName = emoteSet.info?.name {
                                TVSevenTvTag(text: "IN \(setName.uppercased())", tint: TVColor.success)
                            }
                            if savedToLibrary {
                                TVSevenTvTag(text: "SAVED TO LIBRARY", symbol: "checkmark", tint: TVColor.success)
                            }
                        }

                        Text("7TV ID: \(currentItem.emoteID)")
                            .font(TVFont.mono(16))
                            .foregroundStyle(TVColor.caption)
                    }
                    Spacer()
                }

                if let problem {
                    TVSevenTvStatusBanner(text: problem, isError: true)
                } else if let note {
                    TVSevenTvStatusBanner(text: note, isError: false)
                }

                // Inline Rename Alias section
                if canEdit {
                    VStack(alignment: .leading, spacing: 14) {
                        Text("RENAME ALIAS IN THIS SET")
                            .font(TVFont.mono(16, weight: .semibold))
                            .foregroundStyle(TVColor.caption)

                        HStack(spacing: 16) {
                            TextField("Alias (no spaces)", text: $aliasDraft)
                                .font(TVFont.mono(24))
                                .autocorrectionDisabled()
                                .disabled(isRenaming || isRemoving)
                                .onSubmit {
                                    if canSaveAlias { rename(to: aliasDraft) }
                                }
                                .frame(maxWidth: 520)

                            TVSevenTvPill(
                                title: isRenaming ? "Saving…" : "Save Alias",
                                symbol: "checkmark",
                                emphasized: true,
                                disabled: !canSaveAlias
                            ) {
                                rename(to: aliasDraft)
                            }

                            if currentItem.renamed {
                                TVSevenTvPill(
                                    title: "Reset to \(currentItem.name)",
                                    symbol: "arrow.uturn.backward",
                                    disabled: isRenaming || isRemoving
                                ) {
                                    aliasDraft = currentItem.name
                                    rename(to: currentItem.name)
                                }
                            }
                        }

                        if !aliasDraft.isEmpty && SevenTvRule.cleanAlias(aliasDraft) == nil {
                            Text("Aliases must be 1–100 characters with no spaces.")
                                .font(TVFont.mono(16))
                                .foregroundStyle(TVColor.error)
                        }
                    }
                    .padding(24)
                    .background(TVColor.surface, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                }

                // Action row
                HStack(spacing: 16) {
                    if canAddToAnotherSet {
                        TVSevenTvPill(title: "Add to Another Set…", symbol: "plus.rectangle.on.folder") {
                            addToSetPicker = appModel.sevenTv.addToSetPicker(
                                emote: currentItem.asHit,
                                setModel: setModels
                            )
                        }
                    }

                    if isSignedIn && appModel.capabilities.library {
                        TVSevenTvPill(
                            title: savedToLibrary ? "Saved to Library" : (isSavingLibrary ? "Saving…" : "Save to Library"),
                            symbol: savedToLibrary ? "checkmark.circle.fill" : "square.and.arrow.down",
                            active: savedToLibrary,
                            disabled: isSavingLibrary
                        ) {
                            saveToLibrary()
                        }
                    }

                    Spacer()

                    if canEdit {
                        if confirmingRemove {
                            TVSevenTvPill(
                                title: isRemoving ? "Removing…" : "Confirm Remove",
                                symbol: "trash.fill",
                                destructive: true,
                                disabled: isRemoving
                            ) {
                                removeEmote()
                            }
                            TVSevenTvPill(title: "Keep", symbol: "xmark", disabled: isRemoving) {
                                confirmingRemove = false
                            }
                        } else {
                            TVSevenTvPill(
                                title: "Remove from Set",
                                symbol: "trash",
                                destructive: true,
                                disabled: isRenaming || isRemoving
                            ) {
                                confirmingRemove = true
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 80)
            .padding(.vertical, 56)
        }
        .background(TVColor.bg.ignoresSafeArea())
        .onExitCommand {
            dismiss()
        }
        .sheet(item: $addToSetPicker) { picker in
            TVSevenTvAddSheet(picker: picker)
        }
    }

    private func rename(to raw: String) {
        problem = nil
        note = nil
        let target = currentItem
        if let clean = SevenTvRule.cleanAlias(raw),
           let holder = emoteSet.emote(aliased: clean),
           holder.id != target.id
        {
            problem = TVSevenTvCopy.message(for: SevenTvError.nameTaken(conflictEmoteID: holder.emoteID, alias: clean))
            return
        }
        isRenaming = true
        Task {
            defer { isRenaming = false }
            do {
                try await emoteSet.rename(target, to: raw)
                let finalName = SevenTvRule.cleanAlias(raw) ?? raw
                aliasDraft = finalName
                note = "Renamed to \"\(finalName)\"."
                onChanged("Renamed emote to \"\(finalName)\".")
            } catch {
                problem = TVSevenTvCopy.message(for: error)
            }
        }
    }

    private func saveToLibrary() {
        guard !isSavingLibrary else { return }
        problem = nil
        note = nil
        isSavingLibrary = true
        Task {
            defer { isSavingLibrary = false }
            do {
                _ = try await appModel.library.saveEmote(id: currentItem.emoteID)
                savedToLibrary = true
                note = "Saved \"\(currentItem.alias)\" to your Capystore library."
            } catch {
                problem = "Could not save emote to your Capystore library."
            }
        }
    }

    private func removeEmote() {
        guard !isRemoving else { return }
        problem = nil
        isRemoving = true
        let target = currentItem
        Task {
            defer { isRemoving = false }
            do {
                try await emoteSet.remove(target)
                onChanged("Removed \"\(target.alias)\" from \(emoteSet.info?.name ?? "set").")
                dismiss()
            } catch {
                problem = TVSevenTvCopy.message(for: error)
                confirmingRemove = false
            }
        }
    }
}
