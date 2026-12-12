import CobaltKit
import SwiftUI
import UniformTypeIdentifiers

/// Settings section for the on-device Unkernel Linux runtime (`cloud` / `hybrid` / `unkernel`,
/// rootfs profile, R2 `.erofs` 1-tap downloader & updater, local LLM for `fx`, keep-screen-awake,
/// idle auto-sleep, LAN egress, smoke test, and terminal shortcut).
struct UnkernelSettingsSection: View {
    let model: AppModel

    @State private var showImporter = false
    @State private var importNote: String?
    @State private var importError: String?
    @State private var updateNote: String?
    @State private var working = false
    @State private var confirmRestartVM = false
    @State private var showModelPicker = false
    @State private var smokeReport: UnkernelSmokeReport?
    @State private var actionError: String?

    @State private var cloudAPIKeyDraft = ""
    @State private var cloudKeyError: String?
    @State private var cloudKeyNote: String?
    @State private var fetchedCloudModels: [UnkernelCloudProvider: [UnkernelCloudModelDescriptor]] = [:]
    @State private var fetchingCloudModels = false
    @State private var cloudModelsError: String?
    @State private var testingCloudConnection = false
    @State private var cloudTestResult: UnkernelCloudTestResult?

    private static let idleChoices: [(label: String, seconds: Int)] = [
        ("30s", 30),
        ("60s", 60),
        ("180s", 180),
        ("manual", 0),
    ]

    private var store: UnkernelStore { model.unkernel }
    private var snap: UnkernelSnapshot { store.snapshot }
    private var download: UnkernelDownloadState { store.downloadState }

    private var preferredImageInstalled: Bool {
        let target = model.settings.unkernelProfile.defaultImageName
        return store.installedImageList.contains { $0.name == target }
    }

    private var hasActiveWork: Bool {
        !snap.activePTYs.filter({ !$0.exited }).isEmpty
            || store.activities.contains(where: \.running)
            || store.acp.snapshot.isActive
    }

    private var lanConfigKey: String {
        "\(model.settings.unkernelLANLLMURL)|\(model.settings.unkernelLANLLMModel)"
    }

    private var cloudConfigKey: String {
        "\(model.settings.unkernelCloudProvider.rawValue)|\(model.settings.unkernelCloudCustomURL)|\(model.settings.unkernelCloudModel)|\(model.settings.unkernelCloudKeyRevision)"
    }

    private var activeCloudProvider: UnkernelCloudProvider {
        model.settings.unkernelCloudProvider
    }

    private var availableCloudModels: [UnkernelCloudModelDescriptor] {
        let fetched = fetchedCloudModels[activeCloudProvider] ?? []
        if !fetched.isEmpty {
            return fetched
        }
        return activeCloudProvider.curatedModels
    }

    var body: some View {
        Section {
            if !snap.isSupported {
                unsupportedCallout
            } else {
                runtimeControls
                rootfsControls
                localLLMControls
                quickActions
            }
        } header: {
            SettingsRows.header("on-device linux")
        } footer: {
            SettingsRows.footer(footerText)
        }
        .task {
            guard snap.isSupported else { return }
            await store.refreshInstalledImages()
            await syncLLMSettings()
        }
        .onChange(of: model.settings.unkernelProfile) { _, profile in
            guard snap.isSupported else { return }
            updateNote = nil
            Task { await store.setPreferredProfile(profile) }
        }
        .onChange(of: model.settings.unkernelLLMPreset) { _, _ in
            guard snap.isSupported else { return }
            Task { await syncLLMSettings() }
        }
        .task(id: lanConfigKey) {
            guard snap.isSupported, model.settings.unkernelLLMPreset == .macLan else { return }
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            await syncLLMSettings()
        }
        .task(id: cloudConfigKey) {
            guard snap.isSupported, model.settings.unkernelLLMPreset == .cloud else { return }
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            await syncLLMSettings()
        }
        .onChange(of: model.settings.unkernelCloudProvider) { _, _ in
            cloudAPIKeyDraft = ""
            cloudKeyError = nil
            cloudKeyNote = nil
            cloudModelsError = nil
            cloudTestResult = nil
        }
        .confirmationDialog(
            "restart on-device linux?",
            isPresented: $confirmRestartVM,
            titleVisibility: .visible
        ) {
            Button("restart vm", role: .destructive) {
                Task { await restartVM() }
            }
            Button(Copy.cancel, role: .cancel) {}
        } message: {
            Text("open terminal sessions, running commands, and active fx chats will stop and ram will be reclaimed.")
        }
        .sheet(isPresented: $showModelPicker) {
            LocalModelPickerView(model: model)
        }
        .fileImporter(
            isPresented: $showImporter,
            allowedContentTypes: [.data, .item]
        ) { result in
            switch result {
            case let .success(url):
                Task { await importImage(from: url) }
            case let .failure(error):
                importError = error.localizedDescription.lowercased()
            }
        }
    }

    // MARK: - Unsupported Gate

    private var unsupportedCallout: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle")
                .foregroundStyle(CobaltColor.collection)
                .frame(width: 24)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("requires ios 27 / macos 27")
                    .font(CobaltType.bodyMedium)
                    .foregroundStyle(CobaltColor.text)
                Text("on-device linux needs webkit jspi support. cloud mode stays active on this device.")
                    .font(CobaltType.captionSmall)
                    .foregroundStyle(.secondary)
                    .lineSpacing(2)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("settings.unkernel.unsupported")
    }

    // MARK: - Runtime Controls

    @ViewBuilder
    private var runtimeControls: some View {
        Picker(selection: Binding(
            get: { model.settings.computeEngineMode },
            set: { next in
                guard model.settings.computeEngineMode != next else { return }
                model.settings.computeEngineMode = next
                Analytics.event("unkernel_settings_changed", values: [
                    "setting": .string("compute_mode"),
                    "value_str": .string(next.rawValue),
                ])
            }
        )) {
            Text("cloud").tag(ComputeEngineMode.cloud)
            Text("hybrid").tag(ComputeEngineMode.hybrid)
            Text("unkernel").tag(ComputeEngineMode.unkernel)
        } label: {
            Label("compute mode", systemImage: "cpu")
        }

        Picker(selection: Binding(
            get: { model.settings.unkernelProfile },
            set: { next in
                guard model.settings.unkernelProfile != next else { return }
                model.settings.unkernelProfile = next
                Analytics.event("unkernel_settings_changed", values: [
                    "setting": .string("rootfs_profile"),
                    "value_str": .string(next.rawValue),
                ])
            }
        )) {
            Text("full (512 mb)").tag(UnkernelProfile.full)
            Text("workbench (384 mb)").tag(UnkernelProfile.workbench)
        } label: {
            Label("rootfs profile", systemImage: "shippingbox")
        }

        Picker(selection: Binding(
            get: { normalizedIdleSeconds(model.settings.unkernelIdleSleepSeconds) },
            set: { seconds in
                guard model.settings.unkernelIdleSleepSeconds != seconds else { return }
                model.settings.unkernelIdleSleepSeconds = seconds
                Analytics.event("unkernel_settings_changed", values: [
                    "setting": .string("idle_sleep_s"),
                    "value_str": .string("\(seconds)"),
                ])
                Task { await store.setIdleTimeoutSeconds(seconds) }
            }
        )) {
            ForEach(Self.idleChoices, id: \.seconds) { choice in
                Text(choice.label).tag(choice.seconds)
            }
        } label: {
            Label("idle auto-sleep", systemImage: "moon")
        }

        Toggle(isOn: Binding(
            get: { model.settings.unkernelKeepScreenAwake },
            set: { awake in
                guard model.settings.unkernelKeepScreenAwake != awake else { return }
                model.settings.unkernelKeepScreenAwake = awake
                Analytics.event("unkernel_settings_changed", values: [
                    "setting": .string("keep_screen_awake"),
                    "value_str": .string(awake ? "true" : "false"),
                ])
            }
        )) {
            VStack(alignment: .leading, spacing: 2) {
                Label("keep screen awake", systemImage: "sun.max")
                Text("ios suspends wkwebview when locked; keeps sessions & downloads alive")
                    .font(CobaltType.captionSmall)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityIdentifier("settings.unkernel.keepScreenAwake")

        Toggle(isOn: Binding(
            get: { model.settings.unkernelAllowLanEgress },
            set: { allow in
                guard model.settings.unkernelAllowLanEgress != allow else { return }
                model.settings.unkernelAllowLanEgress = allow
                Analytics.event("unkernel_settings_changed", values: [
                    "setting": .string("allow_lan_egress"),
                    "value_str": .string(allow ? "true" : "false"),
                ])
                Task { await store.setAllowLanEgress(allow) }
            }
        )) {
            Label("allow lan egress", systemImage: "network")
        }
    }

    // MARK: - Rootfs R2 Downloader & Images

    @ViewBuilder
    private var rootfsControls: some View {
        if store.installedImageList.isEmpty {
            SettingsRows.row("rootfs images", "internaldrive") {
                SettingsRows.value("not installed")
            }
        } else {
            ForEach(store.installedImageList) { image in
                SettingsRows.row(image.name, "internaldrive") {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(Copy.storage(image.bytes))
                            .font(Font.cobalt(12.5))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                        if let sha = image.sha256, !sha.isEmpty {
                            Text("sha \(sha.prefix(8))")
                                .font(CobaltType.badge)
                                .foregroundStyle(.tertiary)
                                .monospacedDigit()
                        }
                    }
                }
            }
        }

        if download.isActive {
            downloadProgressRow
        } else {
            if !preferredImageInstalled || download.availableUpdateVersion != nil {
                Button {
                    Task { await downloadRootfs() }
                } label: {
                    Label(
                        downloadButtonTitle,
                        systemImage: download.availableUpdateVersion != nil
                            ? "arrow.down.circle.fill"
                            : "arrow.down.circle"
                    )
                    .foregroundStyle(CobaltColor.linkBlue)
                }
                .accessibilityIdentifier("settings.unkernel.downloadRootfs")
            }

            Button {
                Task { await checkForUpdates() }
            } label: {
                Label("check for updates", systemImage: "arrow.triangle.2.circlepath")
            }
            .accessibilityIdentifier("settings.unkernel.checkUpdates")

            Button {
                importError = nil
                importNote = nil
                showImporter = true
            } label: {
                Label("import .erofs from files", systemImage: "square.and.arrow.down")
            }
            .accessibilityIdentifier("settings.unkernel.importErofs")
        }

        if let updateNote {
            Text(updateNote)
                .font(CobaltType.captionSmall)
                .foregroundStyle(CobaltColor.success)
        }

        if download.phase == .failed, let err = download.error, !err.isEmpty {
            SettingsRows.problem(err.lowercased())
        }

        if let importNote {
            Text(importNote)
                .font(CobaltType.captionSmall)
                .foregroundStyle(CobaltColor.success)
        }

        if let importError {
            SettingsRows.problem(importError)
        }
    }

    private var downloadButtonTitle: String {
        if let version = download.availableUpdateVersion, !version.isEmpty {
            return "update available (\(version.lowercased()))"
        }
        return "download from capystore"
    }

    private var downloadProgressRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(downloadPhaseLabel)
                    .font(CobaltType.caption)
                    .foregroundStyle(CobaltColor.text)
                    .lineLimit(1)
                Spacer(minLength: 6)
                if download.phase == .downloading, download.totalBytes > 0 {
                    Text("\(Int((download.progress * 100).rounded()))%")
                        .font(CobaltType.badge)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Button("cancel", role: .destructive) {
                    store.cancelRootfsDownload()
                }
                .font(CobaltType.captionSmall)
                .buttonStyle(.borderless)
                .accessibilityIdentifier("settings.unkernel.cancelDownload")
            }
            if download.phase == .downloading {
                ProgressView(value: download.progress)
                    .tint(CobaltColor.linkBlue)
                if download.totalBytes > 0 {
                    Text("\(Copy.storage(download.bytesReceived)) / \(Copy.storage(download.totalBytes))")
                        .font(CobaltType.captionSmall)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            } else {
                ProgressView()
                    .controlSize(.small)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.unkernel.downloadProgress")
    }

    private var downloadPhaseLabel: String {
        let name = download.imageName ?? model.settings.unkernelProfile.defaultImageName
        switch download.phase {
        case .checking: return "checking manifest…"
        case .downloading: return "downloading \(name)…"
        case .verifying: return "verifying sha-256…"
        case .installing: return "installing \(name)…"
        case .completed: return "installed \(name)"
        case .failed: return "download failed"
        case .idle: return ""
        }
    }

    // MARK: - Local LLM for fx

    @ViewBuilder
    private var localLLMControls: some View {
        Picker(selection: Binding(
            get: { model.settings.unkernelLLMPreset },
            set: { next in
                guard model.settings.unkernelLLMPreset != next else { return }
                model.settings.unkernelLLMPreset = next
                Analytics.event("unkernel_settings_changed", values: [
                    "setting": .string("fx_llm_preset"),
                    "value_str": .string(next.telemetryValue),
                ])
            }
        )) {
            Text("apple on-device").tag(UnkernelLLMProviderPreset.appleLocal)
            Text("downloaded (mlx)").tag(UnkernelLLMProviderPreset.onDeviceMLX)
            Text("mac lan (ollama/mlx)").tag(UnkernelLLMProviderPreset.macLan)
            Text("cloud api").tag(UnkernelLLMProviderPreset.cloud)
        } label: {
            Label("fx local llm", systemImage: "sparkles")
        }
        .accessibilityIdentifier("settings.unkernel.llmPreset")

        switch model.settings.unkernelLLMPreset {
        case .appleLocal:
            appleFoundationModelsBadge
        case .onDeviceMLX:
            onDeviceMLXBadge
        case .macLan:
            LabeledContent {
                TextField(
                    "lan url",
                    text: Binding(
                        get: { model.settings.unkernelLANLLMURL },
                        set: { model.settings.unkernelLANLLMURL = $0 }
                    ),
                    prompt: Text("http://192.168.1.x:11434/v1")
                )
                .font(Font.cobalt(12))
                .multilineTextAlignment(.trailing)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .keyboardType(.URL)
                #endif
                .onSubmit { Task { await syncLLMSettings() } }
            } label: {
                Label("lan server", systemImage: "server.rack")
            }
            .accessibilityIdentifier("settings.unkernel.lanLLMURL")

            LabeledContent {
                TextField(
                    "model",
                    text: Binding(
                        get: { model.settings.unkernelLANLLMModel },
                        set: { model.settings.unkernelLANLLMModel = $0 }
                    ),
                    prompt: Text("qwen3-coder:30b")
                )
                .font(Font.cobalt(12))
                .multilineTextAlignment(.trailing)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .onSubmit { Task { await syncLLMSettings() } }
            } label: {
                Label("lan model", systemImage: "cube")
            }
            .accessibilityIdentifier("settings.unkernel.lanLLMModel")

            Text("proxied safely via cobalt-llm.internal (lan egress stays off)")
                .font(CobaltType.captionSmall)
                .foregroundStyle(.secondary)
        case .cloud:
            cloudProviderControls
        }

        Button {
            showModelPicker = true
        } label: {
            HStack {
                Label("on-device model picker", systemImage: "square.and.arrow.down.on.square")
                Spacer(minLength: 6)
                if model.localModels.snapshot.activeDownloadCount > 0 {
                    Text("downloading…")
                        .font(CobaltType.badge)
                        .foregroundStyle(CobaltColor.linkBlue)
                } else {
                    Text("\(model.localModels.snapshot.installedModels.count) ready")
                        .font(CobaltType.badge)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
        }
        .accessibilityIdentifier("settings.unkernel.openModelPicker")
    }

    private var onDeviceMLXBadge: some View {
        let mlx = store.llmStatus.mlxStatus
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Circle()
                    .fill(mlx.ready ? CobaltColor.success : CobaltColor.collection)
                    .frame(width: 7, height: 7)
                    .accessibilityHidden(true)
                Text(onDeviceMLXBadgeText(mlx))
                    .font(CobaltType.captionSmall)
                    .foregroundStyle(mlx.ready ? CobaltColor.text : CobaltColor.collection)
                    .monospacedDigit()
            }
            if !mlx.ready, let reason = mlx.reason, !reason.isEmpty {
                Text(reason.lowercased())
                    .font(CobaltType.badge)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("settings.unkernel.mlxModelBadge")
    }

    private func onDeviceMLXBadgeText(_ mlx: UnkernelLocalMLXStatus) -> String {
        if mlx.ready, let name = mlx.displayName {
            let ctxK = max(1, mlx.contextWindow / 1024)
            return "\(name.lowercased()) · \(ctxK)k ctx · mlx"
        }
        return "no downloaded mlx model selected"
    }

    private var appleFoundationModelsBadge: some View {
        let apple = store.llmStatus.appleStatus
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Circle()
                    .fill(apple.available ? CobaltColor.success : CobaltColor.collection)
                    .frame(width: 7, height: 7)
                    .accessibilityHidden(true)
                Text(appleModelBadgeText(apple))
                    .font(CobaltType.captionSmall)
                    .foregroundStyle(apple.available ? CobaltColor.text : CobaltColor.collection)
                    .monospacedDigit()
            }
            if !apple.available, let reason = apple.reason, !reason.isEmpty {
                Text(reason.lowercased())
                    .font(CobaltType.badge)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("settings.unkernel.appleModelBadge")
    }

    private func appleModelBadgeText(_ apple: UnkernelAppleModelStatus) -> String {
        guard apple.available else {
            return "apple intelligence unavailable"
        }
        let ctxK = max(1, apple.contextSize / 1024)
        if apple.variantName.localizedCaseInsensitiveContains("advanced") {
            return "afm 3 core advanced · \(ctxK)k ctx · 0 mb jetsam"
        }
        return "afm 3 core · \(ctxK)k ctx · 0 mb jetsam"
    }

    // MARK: - Cloud Provider Controls

    @ViewBuilder
    private var cloudProviderControls: some View {
        let provider = activeCloudProvider
        let hasKey = model.settings.hasUnkernelCloudAPIKey(for: provider)

        cloudStatusBadge

        Picker(selection: Binding(
            get: { model.settings.unkernelCloudProvider },
            set: { next in
                guard model.settings.unkernelCloudProvider != next else { return }
                model.settings.unkernelCloudProvider = next
                Analytics.event("unkernel_settings_changed", values: [
                    "setting": .string("fx_cloud_provider"),
                    "value_str": .string(next.rawValue),
                ])
            }
        )) {
            ForEach(UnkernelCloudProvider.allCases) { item in
                Text(item.displayName.lowercased()).tag(item)
            }
        } label: {
            Label("cloud provider", systemImage: "cloud")
        }
        .accessibilityIdentifier("settings.unkernel.cloudProvider")

        if provider == .custom {
            LabeledContent {
                TextField(
                    "base url",
                    text: Binding(
                        get: { model.settings.unkernelCloudCustomURL },
                        set: { model.settings.unkernelCloudCustomURL = $0 }
                    ),
                    prompt: Text("https://api.example.com/v1")
                )
                .font(Font.cobalt(12))
                .multilineTextAlignment(.trailing)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .keyboardType(.URL)
                #endif
                .onSubmit { Task { await syncLLMSettings() } }
            } label: {
                Label("base url", systemImage: "link")
            }
            .accessibilityIdentifier("settings.unkernel.cloudCustomURL")
        }

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Label("api key", systemImage: hasKey ? "lock.fill" : "key")
                Spacer(minLength: 6)
                Text(hasKey ? "saved in keychain" : (provider.requiresAPIKey ? "required" : "optional"))
                    .font(CobaltType.badge)
                    .foregroundStyle(hasKey ? CobaltColor.success : .secondary)
            }

            HStack(spacing: 8) {
                SecureField(
                    hasKey ? "paste new key to replace" : provider.apiKeyPlaceholder,
                    text: $cloudAPIKeyDraft
                )
                .font(Font.cobalt(12))
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .onSubmit {
                    saveCloudAPIKey()
                }
                .accessibilityIdentifier("settings.unkernel.cloudAPIKey")

                if !cloudAPIKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Button("save") {
                        saveCloudAPIKey()
                    }
                    .font(CobaltType.captionSmall)
                    .buttonStyle(.borderless)
                    .foregroundStyle(CobaltColor.linkBlue)
                    .accessibilityIdentifier("settings.unkernel.cloudAPIKeySave")
                }

                if hasKey {
                    Button("clear", role: .destructive) {
                        clearCloudAPIKey()
                    }
                    .font(CobaltType.captionSmall)
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("settings.unkernel.cloudAPIKeyClear")
                }
            }

            if let cloudKeyNote {
                Text(cloudKeyNote)
                    .font(CobaltType.badge)
                    .foregroundStyle(CobaltColor.success)
            }
            if let cloudKeyError {
                SettingsRows.problem(cloudKeyError)
            }
        }
        .padding(.vertical, 2)

        if !availableCloudModels.isEmpty {
            let currentModel = model.settings.unkernelCloudModel
            Picker(selection: Binding(
                get: { currentModel },
                set: { next in
                    guard !next.isEmpty else { return }
                    model.settings.unkernelCloudModel = next
                }
            )) {
                if !currentModel.isEmpty,
                   !availableCloudModels.contains(where: { $0.id == currentModel })
                {
                    Text("\(currentModel) (custom)").tag(currentModel)
                }
                ForEach(availableCloudModels) { desc in
                    Text(desc.displayName == desc.id ? desc.id : "\(desc.displayName) · \(desc.id)")
                        .tag(desc.id)
                }
            } label: {
                Label("preset model", systemImage: "cpu")
            }
            .accessibilityIdentifier("settings.unkernel.cloudModelPicker")
        }

        LabeledContent {
            TextField(
                "model id",
                text: Binding(
                    get: { model.settings.unkernelCloudModel },
                    set: { model.settings.unkernelCloudModel = $0 }
                ),
                prompt: Text(provider.defaultModelID.isEmpty ? "e.g. gpt-5" : provider.defaultModelID)
            )
            .font(Font.cobalt(12))
            .multilineTextAlignment(.trailing)
            .autocorrectionDisabled()
            #if os(iOS)
            .textInputAutocapitalization(.never)
            #endif
            .onSubmit { Task { await syncLLMSettings() } }
        } label: {
            Label("model id", systemImage: "cube")
        }
        .accessibilityIdentifier("settings.unkernel.cloudModelID")

        HStack(spacing: 12) {
            Button {
                Task { await refreshCloudModels() }
            } label: {
                if fetchingCloudModels {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text("fetching models…")
                    }
                } else {
                    Label("refresh /models", systemImage: "arrow.clockwise")
                }
            }
            .font(CobaltType.captionSmall)
            .buttonStyle(.borderless)
            .disabled(fetchingCloudModels || testingCloudConnection)
            .accessibilityIdentifier("settings.unkernel.cloudRefreshModels")

            Spacer(minLength: 6)

            Button {
                Task { await runCloudConnectionTest() }
            } label: {
                if testingCloudConnection {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text("testing…")
                    }
                } else {
                    Label("test connection", systemImage: "bolt.horizontal")
                }
            }
            .font(CobaltType.captionSmall)
            .buttonStyle(.borderless)
            .foregroundStyle(CobaltColor.linkBlue)
            .disabled(testingCloudConnection || fetchingCloudModels)
            .accessibilityIdentifier("settings.unkernel.cloudTestConnection")
        }

        if let cloudModelsError {
            SettingsRows.problem(cloudModelsError)
        }

        if let result = cloudTestResult {
            HStack(spacing: 6) {
                Image(systemName: result.ok ? Symbol.done : Symbol.error)
                    .foregroundStyle(result.ok ? CobaltColor.success : CobaltColor.errorText)
                Text(result.message.lowercased())
                    .font(CobaltType.captionSmall)
                    .foregroundStyle(result.ok ? CobaltColor.success : CobaltColor.errorText)
                    .monospacedDigit()
            }
            .accessibilityIdentifier("settings.unkernel.cloudTestResult")
        }

        Text("keys stay in apple keychain on this device — proxied safely via cobalt-llm.internal/cloud/v1")
            .font(CobaltType.captionSmall)
            .foregroundStyle(.secondary)
    }

    private var cloudStatusBadge: some View {
        let cloud = store.llmStatus.cloudStatus
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Circle()
                    .fill(cloud.configured ? CobaltColor.success : CobaltColor.collection)
                    .frame(width: 7, height: 7)
                    .accessibilityHidden(true)
                Text(cloudStatusBadgeText(cloud))
                    .font(CobaltType.captionSmall)
                    .foregroundStyle(cloud.configured ? CobaltColor.text : CobaltColor.collection)
                    .monospacedDigit()
            }
            if !cloud.configured, let reason = cloud.reason, !reason.isEmpty {
                Text(reason.lowercased())
                    .font(CobaltType.badge)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("settings.unkernel.cloudModelBadge")
    }

    private func cloudStatusBadgeText(_ cloud: UnkernelCloudStatus) -> String {
        if cloud.configured {
            let ctx = TerminalLLMStatusFormatter.formatCloudContext(cloud.contextWindow)
            let slug = TerminalLLMStatusFormatter.shortCloudModelName(cloud.modelID)
            return "\(cloud.provider.shortName) · \(slug) · \(ctx) ctx · keychain"
        }
        return "\(cloud.provider.shortName) · setup needed"
    }

    private func saveCloudAPIKey() {
        cloudKeyError = nil
        cloudKeyNote = nil
        cloudTestResult = nil
        let trimmed = cloudAPIKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            try model.settings.setUnkernelCloudAPIKey(trimmed, for: activeCloudProvider)
            cloudAPIKeyDraft = ""
            cloudKeyNote = "saved \(activeCloudProvider.shortName) key in keychain"
            Task { await syncLLMSettings() }
        } catch {
            cloudKeyError = "could not save key in keychain: \(error.localizedDescription.lowercased())"
        }
    }

    private func clearCloudAPIKey() {
        cloudKeyError = nil
        cloudKeyNote = nil
        cloudTestResult = nil
        cloudAPIKeyDraft = ""
        model.settings.clearUnkernelCloudAPIKey(for: activeCloudProvider)
        Task { await syncLLMSettings() }
    }

    private func currentCloudConfigForAction() -> UnkernelCloudConfiguration {
        let draftKey = cloudAPIKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        return model.settings.unkernelCloudConfiguration(
            for: activeCloudProvider,
            apiKeyOverride: draftKey.isEmpty ? nil : draftKey
        )
    }

    private func refreshCloudModels() async {
        fetchingCloudModels = true
        cloudModelsError = nil
        defer { fetchingCloudModels = false }
        let provider = activeCloudProvider
        let config = currentCloudConfigForAction()
        do {
            let models = try await store.fetchCloudModels(configuration: config)
            fetchedCloudModels[provider] = models
            if model.settings.unkernelCloudModel.isEmpty, let first = models.first {
                model.settings.unkernelCloudModel = first.id
            }
            cloudTestResult = UnkernelCloudTestResult(
                ok: true,
                latencyMs: 0,
                modelCount: models.count,
                message: "loaded \(models.count) \(models.count == 1 ? "model" : "models") from \(provider.shortName)"
            )
        } catch {
            cloudModelsError = error.localizedDescription.lowercased()
        }
    }

    private func runCloudConnectionTest() async {
        testingCloudConnection = true
        cloudTestResult = nil
        cloudModelsError = nil
        defer { testingCloudConnection = false }
        let config = currentCloudConfigForAction()
        cloudTestResult = await store.testCloudConnection(configuration: config)
    }

    // MARK: - Quick Actions

    @ViewBuilder
    private var quickActions: some View {
        NavigationLink {
            TerminalScreen(model: model)
        } label: {
            Label("open terminal", systemImage: Symbol.PhoneNav.terminal)
        }
        .accessibilityIdentifier("settings.unkernel.openTerminal")

        Button {
            Task { await runSmokeTest() }
        } label: {
            Label(working ? "running smoke test…" : "run ios 27 smoke test", systemImage: "checkmark.shield")
        }
        .disabled(working || !snap.isSupported)
        .accessibilityIdentifier("settings.unkernel.smokeTest")

        Button {
            if hasActiveWork {
                confirmRestartVM = true
            } else {
                Task { await restartVM() }
            }
        } label: {
            Label("restart vm (reclaim ram)", systemImage: Symbol.retry)
        }
        .disabled(working || !snap.isSupported)
        .accessibilityIdentifier("settings.unkernel.restartVM")

        if let actionError {
            SettingsRows.problem(actionError)
        }

        if let smokeReport {
            smokeResultView(smokeReport)
        }
    }

    private func smokeResultView(_ report: UnkernelSmokeReport) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Label(
                    report.ok ? "smoke test passed" : "smoke test failed",
                    systemImage: report.ok ? Symbol.done : Symbol.error
                )
                .font(CobaltType.caption)
                .foregroundStyle(report.ok ? CobaltColor.success : CobaltColor.errorText)
                Spacer()
                if let mips = report.jitMips {
                    Text("\(Int(mips.rounded())) mips")
                        .font(CobaltType.badge)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            if let jit = report.jitStats {
                Text("jit compiled \(jit.compiled) · retained \(jit.retained) · gc nudges \(jit.gcNudges)")
                    .font(CobaltType.captionSmall)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            if let err = report.error, !err.isEmpty {
                SettingsRows.problem(err.lowercased())
            }
        }
        .padding(.vertical, 2)
    }

    private var footerText: String {
        if !snap.isSupported {
            return "on-device linux requires ios 27 or macos 27 with webkit jspi."
        }
        let stateSummary = snap.state.isReady
            ? "vm warm (\(snap.ramMB) mb / \(snap.memoryCapMB) mb)."
            : "vm \(snap.state.rawValue)."
        return "\(stateSummary) cloud mode stays 100% remote; hybrid and unkernel run yt-dlp, ffmpeg, and bash locally in /mnt/io."
    }

    private func normalizedIdleSeconds(_ seconds: Int) -> Int {
        if Self.idleChoices.contains(where: { $0.seconds == seconds }) {
            return seconds
        }
        return seconds <= 0 ? 0 : 60
    }

    // MARK: - Actions

    private func syncLLMSettings() async {
        await model.syncUnkernelLLMSettings()
    }

    private func checkForUpdates() async {
        actionError = nil
        updateNote = nil
        guard let apiKey = model.settings.apiKey(), !apiKey.isEmpty else {
            actionError = "sign in or add an api key to check capystore updates."
            return
        }
        do {
            let manifest = try await store.checkForRootfsManifest(
                apiBaseURL: model.settings.serverURL,
                apiKey: apiKey
            )
            if let update = store.downloadState.availableUpdateVersion, !update.isEmpty {
                updateNote = "update available: \(update.lowercased())"
            } else if preferredImageInstalled {
                updateNote = "up to date · \(manifest.version.lowercased())"
            } else {
                updateNote = "ready to download · \(manifest.version.lowercased())"
            }
        } catch is CancellationError {
            // Cancelled cleanly.
        } catch {
            actionError = error.localizedDescription.lowercased()
        }
    }

    private func downloadRootfs() async {
        actionError = nil
        updateNote = nil
        guard let apiKey = model.settings.apiKey(), !apiKey.isEmpty else {
            actionError = "sign in or add an api key to download from capystore."
            return
        }
        do {
            _ = try await store.downloadRootfs(
                profile: model.settings.unkernelProfile,
                apiBaseURL: model.settings.serverURL,
                apiKey: apiKey
            )
            updateNote = "installed \(model.settings.unkernelProfile.defaultImageName)"
        } catch is CancellationError {
            // User cancelled cleanly; partial file preserved for resume.
        } catch UnkernelDownloadError.cancelled {
            // User cancelled cleanly; partial file preserved for resume.
        } catch {
            actionError = error.localizedDescription.lowercased()
        }
    }

    private func importImage(from url: URL) async {
        importError = nil
        importNote = nil
        let profile = model.settings.unkernelProfile
        let startedAt = ContinuousClock.now
        do {
            let name = try await store.importRootfsImage(from: url)
            let d = startedAt.duration(to: .now)
            let elapsedMs = max(0, Int(d.components.seconds * 1000 + d.components.attoseconds / 1_000_000_000_000_000))
            let bytes = store.installedImageList.first(where: { $0.name == name })?.bytes ?? 0
            Analytics.event("unkernel_rootfs_download", values: [
                "outcome": .string("imported"),
                "profile": .string(profile.rawValue),
                "bytes": .bytes(bytes),
                "bytes_transferred": .int(0),
                "ms": .int(elapsedMs),
                "ok": .bool(true),
            ])
            importNote = "imported \(name)"
        } catch {
            let d = startedAt.duration(to: .now)
            let elapsedMs = max(0, Int(d.components.seconds * 1000 + d.components.attoseconds / 1_000_000_000_000_000))
            Analytics.event("unkernel_rootfs_download", values: [
                "outcome": .string("imported"),
                "profile": .string(profile.rawValue),
                "bytes": .int(0),
                "bytes_transferred": .int(0),
                "ms": .int(elapsedMs),
                "ok": .bool(false),
                "error_code": .string(UnkernelTelemetry.errorCode(error)),
            ])
            importError = error.localizedDescription.lowercased()
        }
    }

    private func runSmokeTest() async {
        working = true
        actionError = nil
        defer { working = false }
        do {
            smokeReport = try await store.runSmokeTest()
        } catch {
            actionError = error.localizedDescription.lowercased()
        }
    }

    private func restartVM() async {
        working = true
        actionError = nil
        defer { working = false }
        do {
            _ = try await store.restart(profile: model.settings.unkernelProfile)
        } catch {
            actionError = error.localizedDescription.lowercased()
        }
    }
}

#if DEBUG
#Preview("settings · unkernel") {
    PreviewHost(.happy, tab: .settings) { model in
        NavigationStack {
            Form { UnkernelSettingsSection(model: model) }.formStyle(.grouped)
        }
    }
}
#endif
