import CobaltKit
import SwiftUI

/// Native SwiftUI Model Picker & Background Download Manager for Cobalt (iPhone Duo + Mac).
///
/// Uses `DuoSplit` on regular-width / unfolded iPhone Duo layouts (curated catalog left,
/// live Jetsam RAM budget + manifest/runtime inspector + `fx` defaults right) and a crisp
/// single-column scroll layout on compact iPhones. Strictly Rule 1–3 compliant: zero disk/JSON
/// on main, and list rows take narrow immutable value inputs.
struct LocalModelPickerView: View {
    let model: AppModel

    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var sizeClass

    @State private var inspectedID: String = LocalModelCatalog.defaultDuoModelID
    @State private var showInspectorSheet = false
    @State private var showCustomRepoSheet = false
    @State private var customRepoInput = ""
    @State private var cellularPromptModel: LocalModelDescriptor?
    @State private var deleteCandidate: LocalModelDescriptor?

    private var store: LocalModelStore { model.localModels }
    private var snapshot: LocalModelLibrarySnapshot { store.snapshot }
    private var device: LocalModelDeviceProfile { snapshot.device }

    private var activeModelID: String {
        switch model.settings.unkernelLLMPreset {
        case .onDeviceMLX:
            let selected = model.settings.localModelSelectedID
            return selected.isEmpty ? LocalModelCatalog.appleBuiltInID : selected
        case .appleLocal:
            return LocalModelCatalog.appleBuiltInID
        case .macLan, .cloud:
            return model.settings.localModelSelectedID.isEmpty
                ? LocalModelCatalog.appleBuiltInID
                : model.settings.localModelSelectedID
        }
    }

    private var isUnkernelVMRunning: Bool {
        let vm = model.unkernel.snapshot.state
        return vm.isReady || vm == .booting
    }

    private var visibleItems: [LocalModelItemState] {
        // Show all device-compatible curated models + custom models; keep higher-tier models
        // visible with a clear RAM badge so users understand what unlocks on Duo/Mac.
        snapshot.items
    }

    private var inspectedItem: LocalModelItemState {
        snapshot.item(for: inspectedID)
            ?? snapshot.item(for: activeModelID)
            ?? snapshot.items.first
            ?? LocalModelItemState(descriptor: LocalModelCatalog.curated[0], phase: .installed)
    }

    private var isRegularSplit: Bool {
        #if os(macOS)
        return true
        #else
        return sizeClass == .regular
        #endif
    }

    var body: some View {
        NavigationStack {
            Group {
                if isRegularSplit {
                    DuoSplit(ratio: 0.56, axes: [.horizontal]) {
                        catalogPane
                    } secondary: {
                        inspectorPane(for: inspectedItem)
                            .background(CobaltColor.sidebar)
                    }
                } else {
                    catalogPane
                }
            }
            .background(CobaltColor.bg)
            .navigationTitle("on-device models")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("done", systemImage: "xmark") { dismiss() }
                        .accessibilityIdentifier("localModels.picker.done")
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("add custom", systemImage: "plus") {
                        customRepoInput = ""
                        showCustomRepoSheet = true
                    }
                    .help("add custom hugging face mlx repo")
                    .accessibilityIdentifier("localModels.picker.addCustom")
                }
            }
        }
        .task {
            store.startObserving()
            await store.refresh()
            if snapshot.item(for: inspectedID) == nil {
                inspectedID = activeModelID
            }
        }
        .sheet(isPresented: $showInspectorSheet) {
            NavigationStack {
                inspectorPane(for: inspectedItem)
                    .background(CobaltColor.bg)
                    .navigationTitle(inspectedItem.descriptor.displayName)
                    #if os(iOS)
                    .navigationBarTitleDisplayMode(.inline)
                    #endif
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("done", systemImage: "xmark") { showInspectorSheet = false }
                        }
                    }
            }
            .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $showCustomRepoSheet) {
            customRepoSheet
        }
        .confirmationDialog(
            cellularDialogTitle,
            isPresented: Binding(
                get: { cellularPromptModel != nil },
                set: { if !$0 { cellularPromptModel = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let desc = cellularPromptModel {
                Button("download now (allow 5g)") {
                    cellularPromptModel = nil
                    Task {
                        await store.startDownload(modelID: desc.id, allowsCellular: true, waitForWiFi: false)
                    }
                }
                Button("wait for wi-fi (background)") {
                    cellularPromptModel = nil
                    Task {
                        await store.startDownload(modelID: desc.id, allowsCellular: false, waitForWiFi: true)
                    }
                }
            }
            Button("cancel", role: .cancel) {
                cellularPromptModel = nil
            }
        } message: {
            if let desc = cellularPromptModel {
                Text("\(desc.displayName) is ~\(formatGB(desc.estimatedDownloadBytes)). downloads run in the background even if you lock your phone or leave capystore.")
            }
        }
        .confirmationDialog(
            "delete model weights?",
            isPresented: Binding(
                get: { deleteCandidate != nil },
                set: { if !$0 { deleteCandidate = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let desc = deleteCandidate {
                Button("delete \(desc.displayName)", role: .destructive) {
                    deleteCandidate = nil
                    Task {
                        if activeModelID == desc.id {
                            await model.selectLocalModel(LocalModelCatalog.appleBuiltInID)
                        }
                        await store.deleteModel(modelID: desc.id)
                    }
                }
            }
            Button("cancel", role: .cancel) {
                deleteCandidate = nil
            }
        } message: {
            if let desc = deleteCandidate {
                Text("removes downloaded weights from this device immediately. you can re-download anytime.")
            }
        }
    }

    private var cellularDialogTitle: String {
        guard let desc = cellularPromptModel else { return "download model?" }
        return "download \(formatGB(desc.estimatedDownloadBytes))?"
    }

    // MARK: - Left / Primary Catalog Pane

    private var catalogPane: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                headerSummaryBar

                if !isRegularSplit {
                    LocalModelJetsamCard(
                        descriptor: inspectedItem.descriptor,
                        device: device,
                        contextCap: model.settings.localModelFxContextCap,
                        vmRunning: isUnkernelVMRunning
                    )
                }

                if let err = store.lastActionError, !err.isEmpty {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(CobaltColor.errorText)
                        Text(err.lowercased())
                            .font(CobaltType.captionSmall)
                            .foregroundStyle(CobaltColor.errorText)
                        Spacer(minLength: 4)
                        Button("dismiss") { store.clearError() }
                            .font(CobaltType.badge)
                            .buttonStyle(.borderless)
                    }
                    .padding(10)
                    .background(CobaltColor.error.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }

                HStack {
                    Text("curated mlx catalog")
                        .font(CobaltType.badge)
                        .foregroundStyle(CobaltColor.caption)
                    Spacer()
                    Text("\(snapshot.installedModels.count) ready · \(formatGB(snapshot.totalInstalledBytes)) on disk")
                        .font(CobaltType.badge)
                        .foregroundStyle(CobaltColor.caption)
                        .monospacedDigit()
                }
                .padding(.horizontal, 2)
                .padding(.top, 2)

                ForEach(visibleItems) { item in
                    LocalModelRowView(
                        item: item,
                        isActive: activeModelID == item.id && (
                            item.descriptor.isBuiltIn
                                ? model.settings.unkernelLLMPreset == .appleLocal
                                : model.settings.unkernelLLMPreset == .onDeviceMLX
                        ),
                        isInspected: isRegularSplit && inspectedID == item.id,
                        device: device,
                        onSelectCard: {
                            inspectedID = item.id
                            if !isRegularSplit {
                                showInspectorSheet = true
                            }
                        },
                        onActivate: {
                            inspectedID = item.id
                            Task { await model.selectLocalModel(item.id) }
                        },
                        onDownload: {
                            inspectedID = item.id
                            initiateDownload(for: item.descriptor)
                        },
                        onPause: {
                            Task { await store.pauseDownload(modelID: item.id) }
                        },
                        onResume: {
                            Task { await store.resumeDownload(modelID: item.id) }
                        },
                        onCancel: {
                            Task { await store.cancelDownload(modelID: item.id) }
                        }
                    )
                }
            }
            .padding(14)
        }
        .accessibilityIdentifier("localModels.picker.catalog")
    }

    private var headerSummaryBar: some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text("downloads continue in background")
                    .font(CobaltType.captionSmall)
                    .foregroundStyle(CobaltColor.caption)
                Text("excluded from icloud backup · verified sha-256")
                    .font(CobaltType.badge)
                    .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 6)
            HStack(spacing: 5) {
                Circle()
                    .fill(device.tier == .phone8GB ? CobaltColor.collection : CobaltColor.success)
                    .frame(width: 6, height: 6)
                Text(device.chipLabel)
                    .font(CobaltType.badge)
                    .foregroundStyle(CobaltColor.text)
                    .monospacedDigit()
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(CobaltColor.surface, in: Capsule())
            .overlay(Capsule().strokeBorder(CobaltColor.hairline, lineWidth: 1))
        }
    }

    // MARK: - Right / Detail Inspector Pane

    private func inspectorPane(for item: LocalModelItemState) -> some View {
        let desc = item.descriptor
        return ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(desc.displayName)
                        .font(CobaltType.sheetTitle)
                        .foregroundStyle(CobaltColor.text)
                    Text("\(desc.vendor) · \(desc.isBuiltIn ? "system daemon" : formatGB(item.totalBytes > 0 ? item.totalBytes : desc.estimatedDownloadBytes))")
                        .font(CobaltType.captionSmall)
                        .foregroundStyle(CobaltColor.caption)
                        .monospacedDigit()
                }

                LocalModelJetsamCard(
                    descriptor: desc,
                    device: device,
                    contextCap: model.settings.localModelFxContextCap,
                    vmRunning: isUnkernelVMRunning
                )

                if item.phase == .failed, let err = item.errorMessage, !err.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(CobaltColor.errorText)
                            Text(err.lowercased())
                                .font(CobaltType.captionSmall)
                                .foregroundStyle(CobaltColor.errorText)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        HStack(spacing: 8) {
                            Button("retry") {
                                Task { await store.resumeDownload(modelID: item.id) }
                            }
                            .font(CobaltType.badge)
                            .buttonStyle(.borderedProminent)
                            .tint(CobaltColor.collection)

                            Button("clear", role: .destructive) {
                                Task { await store.cancelDownload(modelID: item.id) }
                            }
                            .font(CobaltType.badge)
                            .buttonStyle(.bordered)
                        }
                    }
                    .padding(12)
                    .background(CobaltColor.error.opacity(0.14), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(CobaltColor.errorText.opacity(0.3), lineWidth: 1))
                }

                // Manifest & Runtime Details
                VStack(alignment: .leading, spacing: 8) {
                    Text("manifest & runtime")
                        .font(CobaltType.badge)
                        .foregroundStyle(CobaltColor.caption)

                    inspectorKV("repo", desc.repoID)
                    inspectorKV("runtime", desc.parserHint)
                    inspectorKV("license", desc.licenseLabel)
                    inspectorKV("background api", item.waitingForWiFi ? "…bg.local-models.wifi" : "…bg.local-models")
                    inspectorKV("icloud backup", "excluded = true")
                    if let rev = item.resolvedRevision {
                        inspectorKV("pinned rev", String(rev.prefix(12)))
                    }
                }
                .padding(12)
                .background(CobaltColor.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(CobaltColor.hairline, lineWidth: 1))

                // fx Agent Defaults
                VStack(alignment: .leading, spacing: 10) {
                    Text("fx & memory defaults")
                        .font(CobaltType.badge)
                        .foregroundStyle(CobaltColor.caption)

                    Toggle(isOn: Binding(
                        get: { model.settings.localModelFxDisableThinking },
                        set: { next in
                            model.settings.localModelFxDisableThinking = next
                            Task { await model.syncUnkernelLLMSettings() }
                        }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("disable thinking for fx")
                                .font(CobaltType.caption)
                                .foregroundStyle(CobaltColor.text)
                            Text("avoids 3k+ token loops · temp 0.7 · penalty 1.5")
                                .font(CobaltType.badge)
                                .foregroundStyle(CobaltColor.caption)
                        }
                    }

                    Picker("fx context cap", selection: Binding(
                        get: { model.settings.localModelFxContextCap },
                        set: { next in
                            model.settings.localModelFxContextCap = next
                            Task { await model.syncUnkernelLLMSettings() }
                        }
                    )) {
                        Text("4k (ultra safe)").tag(4_096)
                        Text("8k (duo default)").tag(8_192)
                        Text("16k (standalone)").tag(16_384)
                    }
                    .font(CobaltType.caption)

                    Toggle(isOn: Binding(
                        get: { model.settings.localModelEvictOnBackground },
                        set: { model.settings.localModelEvictOnBackground = $0 }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("evict weights on background")
                                .font(CobaltType.caption)
                                .foregroundStyle(CobaltColor.text)
                            Text("frees ram immediately while keeping files on disk")
                                .font(CobaltType.badge)
                                .foregroundStyle(CobaltColor.caption)
                        }
                    }

                    Toggle(isOn: Binding(
                        get: { model.settings.localModelAllowCellular },
                        set: { model.settings.localModelAllowCellular = $0 }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("allow 5g downloads without asking")
                                .font(CobaltType.caption)
                                .foregroundStyle(CobaltColor.text)
                            Text("off by default for models over 1 gb")
                                .font(CobaltType.badge)
                                .foregroundStyle(CobaltColor.caption)
                        }
                    }
                }
                .padding(12)
                .background(CobaltColor.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(CobaltColor.hairline, lineWidth: 1))

                if item.phase == .installed, !desc.isBuiltIn {
                    Button(role: .destructive) {
                        deleteCandidate = desc
                    } label: {
                        HStack {
                            Spacer()
                            Label("delete weights (free \(formatGB(item.installedBytesOnDisk > 0 ? item.installedBytesOnDisk : desc.estimatedDownloadBytes)))", systemImage: "trash")
                                .font(CobaltType.caption)
                            Spacer()
                        }
                        .padding(.vertical, 10)
                    }
                    .buttonStyle(.bordered)
                    .tint(CobaltColor.errorText)
                    .accessibilityIdentifier("localModels.inspector.delete")
                }
            }
            .padding(14)
        }
    }

    private func inspectorKV(_ key: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(key)
                .font(CobaltType.captionSmall)
                .foregroundStyle(CobaltColor.caption)
            Spacer(minLength: 6)
            Text(value)
                .font(CobaltType.badge)
                .foregroundStyle(CobaltColor.text)
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
    }

    private var customRepoSheet: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("org/model-mlx-4bit", text: $customRepoInput)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                } header: {
                    Text("hugging face mlx repository")
                } footer: {
                    Text("enter a public hugging face repo containing mlx safetensors weights + tokenizer files (e.g. mlx-community/Qwen3.5-4B-MLX-4bit).")
                }
            }
            .navigationTitle("add custom model")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("cancel", systemImage: "xmark") { showCustomRepoSheet = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("add", systemImage: "checkmark") {
                        let repo = customRepoInput.trimmingCharacters(in: .whitespacesAndNewlines)
                        showCustomRepoSheet = false
                        Task {
                            if let added = await store.addCustomRepository(repo) {
                                inspectedID = added.id
                            }
                        }
                    }
                    .disabled(!customRepoInput.contains("/"))
                }
            }
        }
        .presentationDetents([.height(260)])
    }

    private func initiateDownload(for descriptor: LocalModelDescriptor) {
        if !model.settings.localModelAllowCellular && descriptor.estimatedDownloadBytes >= 1_000_000_000 {
            cellularPromptModel = descriptor
        } else {
            let allowsCellular = model.settings.localModelAllowCellular || descriptor.estimatedDownloadBytes < 1_000_000_000
            Task {
                await store.startDownload(
                    modelID: descriptor.id,
                    allowsCellular: allowsCellular,
                    waitForWiFi: false
                )
            }
        }
    }

    private func formatGB(_ bytes: Int64) -> String {
        guard bytes > 0 else { return "0 gb" }
        let gb = Double(bytes) / 1_000_000_000.0
        if gb < 0.1 {
            let mb = Double(bytes) / 1_000_000.0
            return String(format: "%.0f mb", mb)
        }
        return String(format: "%.2f gb", gb)
    }
}

// MARK: - Narrow Value Row (Rule 3 Compliant)

private struct LocalModelRowView: View {
    let item: LocalModelItemState
    let isActive: Bool
    let isInspected: Bool
    let device: LocalModelDeviceProfile
    let onSelectCard: () -> Void
    let onActivate: () -> Void
    let onDownload: () -> Void
    let onPause: () -> Void
    let onResume: () -> Void
    let onCancel: () -> Void

    private var desc: LocalModelDescriptor { item.descriptor }
    private var supportedOnDevice: Bool { desc.isSupported(on: device) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 10) {
                brandBadge

                VStack(alignment: .leading, spacing: 2) {
                    Text(desc.displayName)
                        .font(CobaltType.bodySemibold)
                        .foregroundStyle(CobaltColor.text)
                        .lineLimit(1)

                    Text(subtitleLine)
                        .font(CobaltType.captionSmall)
                        .foregroundStyle(CobaltColor.caption)
                        .monospacedDigit()
                        .lineLimit(1)
                }

                Spacer(minLength: 6)

                actionControl
            }

            Text(desc.summary)
                .font(CobaltType.captionSmall)
                .foregroundStyle(CobaltColor.caption)
                .fixedSize(horizontal: false, vertical: true)

            capabilityChips

            if item.phase == .resolving || item.phase == .downloading || item.phase == .verifying || item.phase == .paused || item.phase == .failed {
                downloadStatusStrip
            }
        }
        .padding(12)
        .background(
            (isActive || isInspected) ? CobaltColor.linkBlue.opacity(0.09) : CobaltColor.surface,
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(
                    (isActive || isInspected) ? CobaltColor.linkBlue.opacity(0.6) : CobaltColor.hairline,
                    lineWidth: 1
                )
        }
        .opacity(supportedOnDevice ? 1 : 0.56)
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .onTapGesture(perform: onSelectCard)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("localModels.row.\(desc.id)")
    }

    private var brandBadge: some View {
        let symbol: String
        let tint: Color
        if desc.isBuiltIn {
            symbol = "apple.logo"
            tint = CobaltColor.text
        } else if desc.vendor.contains("prism") {
            symbol = "bolt.fill"
            tint = CobaltColor.collection
        } else if desc.vendor.contains("liquid") {
            symbol = "drop.fill"
            tint = CobaltColor.linkBlue
        } else if desc.vendor.contains("mistral") {
            symbol = "square.grid.3x3.fill"
            tint = CobaltColor.collection
        } else {
            symbol = "sparkles"
            tint = CobaltColor.collectionSet
        }
        return Image(systemName: symbol)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(tint)
            .frame(width: 30, height: 30)
            .background(CobaltColor.elevated, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .accessibilityHidden(true)
    }

    private var subtitleLine: String {
        if desc.isBuiltIn {
            return "afm 3 core · built-in · 0 mb jetsam"
        }
        let bytes = item.totalBytes > 0 ? item.totalBytes : desc.estimatedDownloadBytes
        let gb = String(format: "%.2f gb", Double(bytes) / 1_000_000_000.0)
        return "\(gb) · \(desc.vendor)"
    }

    @ViewBuilder
    private var actionControl: some View {
        if !supportedOnDevice {
            Text("\(Int(desc.minPhysicalRAMGB)) gb+")
                .font(CobaltType.badge)
                .foregroundStyle(CobaltColor.caption)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(CobaltColor.elevated, in: Capsule())
        } else {
            switch item.phase {
            case .installed:
                Button(action: onActivate) {
                    Text(isActive ? "active ✓" : "use")
                        .font(CobaltType.badge)
                        .foregroundStyle(isActive ? CobaltColor.onText : CobaltColor.linkBlue)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(
                            isActive ? CobaltColor.circle : CobaltColor.linkBlue.opacity(0.16),
                            in: Capsule()
                        )
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("localModels.use.\(desc.id)")

            case .available:
                Button(action: onDownload) {
                    Text("download")
                        .font(CobaltType.badge)
                        .foregroundStyle(CobaltColor.text)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(CobaltColor.elevated, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("localModels.download.\(desc.id)")

            case .resolving:
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 30, height: 30)

            case .downloading:
                Button(action: onPause) {
                    ZStack {
                        Circle()
                            .stroke(CobaltColor.hairline, lineWidth: 2.6)
                        Circle()
                            .trim(from: 0, to: max(0.04, item.downloadProgress))
                            .stroke(CobaltColor.linkBlue, style: StrokeStyle(lineWidth: 2.6, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                        RoundedRectangle(cornerRadius: 2, style: .continuous)
                            .fill(CobaltColor.text)
                            .frame(width: 8, height: 8)
                    }
                    .frame(width: 30, height: 30)
                }
                .buttonStyle(.plain)
                .help("pause download (keeps resume data)")
                .accessibilityIdentifier("localModels.pause.\(desc.id)")

            case .verifying:
                HStack(spacing: 4) {
                    ProgressView().controlSize(.mini)
                    Text("sha-256")
                        .font(CobaltType.badge)
                        .foregroundStyle(CobaltColor.success)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(CobaltColor.success.opacity(0.14), in: Capsule())

            case .paused, .failed:
                Button(action: onResume) {
                    Text(item.phase == .failed ? "retry" : "resume")
                        .font(CobaltType.badge)
                        .foregroundStyle(CobaltColor.collection)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(CobaltColor.collectionBack, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("localModels.resume.\(desc.id)")
            }
        }
    }

    private var capabilityChips: some View {
        HStack(spacing: 5) {
            if let badge = desc.badge {
                chip(badge.rawValue, fg: CobaltColor.success, bg: CobaltColor.success.opacity(0.16))
            }
            if desc.supportsThinking {
                chip("thinking", fg: CobaltColor.collectionSet, bg: CobaltColor.collectionSetBack)
            }
            if desc.supportsVision {
                chip("vision", fg: CobaltColor.collection, bg: CobaltColor.collectionBack)
            }
            if desc.supportsTools {
                chip("fx tools", fg: CobaltColor.linkBlue, bg: CobaltColor.linkBlue.opacity(0.16))
            }
            if desc.highCPUWarning {
                chip("high cpu", fg: CobaltColor.errorText, bg: CobaltColor.error.opacity(0.16))
            }
            if !supportedOnDevice {
                chip("needs \(Int(desc.minPhysicalRAMGB)) gb+", fg: CobaltColor.errorText, bg: CobaltColor.error.opacity(0.16))
            }
        }
    }

    private func chip(_ label: String, fg: Color, bg: Color) -> some View {
        Text(label)
            .font(CobaltType.badge)
            .foregroundStyle(fg)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(bg, in: Capsule())
    }

    @ViewBuilder
    private var downloadStatusStrip: some View {
        VStack(alignment: .leading, spacing: 5) {
            switch item.phase {
            case .resolving:
                HStack {
                    Text("resolving hugging face manifest…")
                        .font(CobaltType.badge)
                        .foregroundStyle(CobaltColor.linkBlue)
                    Spacer()
                    Button("cancel", role: .destructive, action: onCancel)
                        .font(CobaltType.badge)
                        .buttonStyle(.borderless)
                }

            case .downloading:
                HStack {
                    Text("shard \(max(1, item.filesCompleted))/\(max(1, item.filesTotal)) · \(formatGB(item.bytesReceived)) / \(formatGB(item.totalBytes))")
                        .font(CobaltType.badge)
                        .foregroundStyle(CobaltColor.linkBlue)
                        .monospacedDigit()
                    Spacer()
                    Text("\(Int((item.downloadProgress * 100).rounded()))%")
                        .font(CobaltType.badge)
                        .foregroundStyle(CobaltColor.linkBlue)
                        .monospacedDigit()
                }
                ProgressView(value: item.downloadProgress)
                    .tint(CobaltColor.linkBlue)
                HStack {
                    Text(item.waitingForWiFi ? "● wi-fi only · background session" : "● background session · safe to leave app")
                        .font(CobaltType.badge)
                        .foregroundStyle(CobaltColor.success)
                    Spacer()
                    Button("cancel", role: .destructive, action: onCancel)
                        .font(CobaltType.badge)
                        .buttonStyle(.borderless)
                }

            case .verifying:
                HStack {
                    Text("verifying lfs sha-256 (background safe)…")
                        .font(CobaltType.badge)
                        .foregroundStyle(CobaltColor.success)
                    Spacer()
                    Text("\(Int((item.verifyProgress * 100).rounded()))%")
                        .font(CobaltType.badge)
                        .foregroundStyle(CobaltColor.success)
                        .monospacedDigit()
                }
                ProgressView(value: item.verifyProgress)
                    .tint(CobaltColor.success)

            case .paused:
                HStack {
                    Text("paused at \(formatGB(item.bytesReceived)) / \(formatGB(item.totalBytes))\(item.hasResumeData ? " · resume data saved" : "")")
                        .font(CobaltType.badge)
                        .foregroundStyle(CobaltColor.collection)
                        .monospacedDigit()
                    Spacer()
                    Button("cancel", role: .destructive, action: onCancel)
                        .font(CobaltType.badge)
                        .buttonStyle(.borderless)
                }

            case .failed:
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(CobaltColor.errorText)
                        .padding(.top, 1)
                    Text((item.errorMessage ?? "download failed").lowercased())
                        .font(CobaltType.badge)
                        .foregroundStyle(CobaltColor.errorText)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 6)
                    Button("clear", role: .destructive, action: onCancel)
                        .font(CobaltType.badge)
                        .buttonStyle(.borderless)
                }

            case .available, .installed:
                EmptyView()
            }
        }
        .padding(9)
        .background(CobaltColor.bg.opacity(0.65), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(CobaltColor.hairline, lineWidth: 1)
        )
    }

    private func formatGB(_ bytes: Int64) -> String {
        guard bytes > 0 else { return "0 gb" }
        let gb = Double(bytes) / 1_000_000_000.0
        if gb < 0.1 {
            return String(format: "%.0f mb", Double(bytes) / 1_000_000.0)
        }
        return String(format: "%.2f gb", gb)
    }
}

// MARK: - Live Jetsam Memory Budget Card

private struct LocalModelJetsamCard: View {
    let descriptor: LocalModelDescriptor
    let device: LocalModelDeviceProfile
    let contextCap: Int
    let vmRunning: Bool

    private var appGB: Double { 0.25 }
    private var weightsGB: Double { Double(descriptor.estimatedWeightsRAMBytes) / 1_073_741_824.0 }
    private var kvGB: Double {
        let bytes = contextCap >= 16_384 ? descriptor.estimatedKV16KBytes : descriptor.estimatedKV8KBytes
        return Double(bytes) / 1_073_741_824.0
    }
    private var procTotalGB: Double { appGB + weightsGB + kvGB }
    private var ceilingGB: Double { max(1.0, device.estimatedProcessCeilingGB) }
    private var headroomGB: Double { max(0, ceilingGB - procTotalGB) }
    private var ratio: Double { procTotalGB / ceilingGB }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("jetsam · \(descriptor.displayName)")
                    .font(CobaltType.badge)
                    .foregroundStyle(CobaltColor.caption)
                    .lineLimit(1)
                Spacer(minLength: 6)
                Text(String(format: "%.2fg / %.1fg cap", procTotalGB, ceilingGB))
                    .font(CobaltType.badge)
                    .foregroundStyle(ratio > 0.92 ? CobaltColor.errorText : (ratio > 0.78 ? CobaltColor.collection : CobaltColor.text))
                    .monospacedDigit()
            }

            GeometryReader { geo in
                let w = geo.size.width
                HStack(spacing: 1.5) {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(Color.gray.opacity(0.65))
                        .frame(width: max(2, w * min(1, appGB / ceilingGB)))
                    if weightsGB > 0 {
                        RoundedRectangle(cornerRadius: 3)
                            .fill(CobaltColor.collectionSet)
                            .frame(width: max(2, w * min(1, weightsGB / ceilingGB)))
                    }
                    if kvGB > 0 {
                        RoundedRectangle(cornerRadius: 3)
                            .fill(CobaltColor.collection)
                            .frame(width: max(2, w * min(1, kvGB / ceilingGB)))
                    }
                    Spacer(minLength: 0)
                }
            }
            .frame(height: 7)
            .background(CobaltColor.elevated, in: Capsule())
            .clipShape(Capsule())

            HStack(spacing: 8) {
                legendDot("app 0.25g", color: .gray)
                if weightsGB > 0 {
                    legendDot(String(format: "weights %.2fg", weightsGB), color: CobaltColor.collectionSet)
                }
                if kvGB > 0 {
                    legendDot(String(format: "%dk kv %.2fg", contextCap / 1024, kvGB), color: CobaltColor.collection)
                }
                Spacer(minLength: 0)
                Text(String(format: "%.2fg free", headroomGB))
                    .font(CobaltType.badge)
                    .foregroundStyle(ratio > 0.92 ? CobaltColor.errorText : CobaltColor.success)
                    .monospacedDigit()
            }

            if vmRunning {
                Text("unkernel webcontent (~0.70g) runs in a separate process within \(Int(device.physicalMemoryGB.rounded())) gb physical ram.")
                    .font(CobaltType.badge)
                    .foregroundStyle(CobaltColor.caption)
            }
        }
        .padding(11)
        .background(CobaltColor.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(CobaltColor.hairline, lineWidth: 1))
    }

    private func legendDot(_ label: String, color: Color) -> some View {
        HStack(spacing: 4) {
            RoundedRectangle(cornerRadius: 2)
                .fill(color)
                .frame(width: 6, height: 6)
            Text(label)
                .font(CobaltType.badge)
                .foregroundStyle(CobaltColor.caption)
                .monospacedDigit()
        }
    }
}
