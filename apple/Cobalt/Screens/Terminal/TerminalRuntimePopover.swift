import CobaltKit
import SwiftUI

/// Option C · Command Rail Runtime Inspector:
/// - Fold-safe, zero-clipping layout for unfolded iPhone Duo (~310 pt rail), keyboard-open posture, and compact sheets.
/// - Honest dual-process Jetsam meter (Cobalt App + MLX Metal vs separate Unkernel WebContent VM).
/// - Live MLX residency, Metal GPU memory, token throughput, unload/preload/cache controls, and 1-tap error recovery.
/// - Eco / Balanced / Max Perf resource tier presets + native stepped SwiftUI `Slider`s with non-destructive staged VM restart.
struct TerminalRuntimePopover: View {
    let model: AppModel
    var onDismiss: (() -> Void)? = nil

    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.lifecycle) private var lifecycle
    @Environment(\.shell) private var shell

    @State private var working = false
    @State private var smokeReport: UnkernelSmokeReport?
    @State private var statusError: String?
    @State private var confirmRestart = false
    @State private var showModelPicker = false
    @State private var expandRawLLMError = false
    @State private var modelSectionExpanded = true
    @State private var scalingSectionExpanded = true
    @State private var vmSectionExpanded = false

    private static let vmJetsamCeilingMB = 1536

    private var store: UnkernelStore { model.unkernel }
    private var snap: UnkernelSnapshot { store.snapshot }
    private var llm: UnkernelLLMServerStatus { store.llmStatus }
    private var device: LocalModelDeviceProfile { model.localModels.snapshot.device }

    private var desiredProfile: UnkernelProfile { model.settings.unkernelProfile }
    private var desiredMemoryCapMB: Int {
        min(maxSafeVMRamMB, max(256, model.settings.effectiveUnkernelMemoryCapMB))
    }
    private var allowLanEgress: Bool { model.settings.unkernelAllowLanEgress }

    private var isPhone8GB: Bool { device.tier == .phone8GB }

    private var vmRamStops: [Int] {
        isPhone8GB ? [256, 384, 512] : [256, 384, 512, 768]
    }
    private var maxSafeVMRamMB: Int { vmRamStops.last ?? 512 }

    private var contextStops: [Int] {
        isPhone8GB ? [4_096, 8_192] : [4_096, 8_192, 16_384]
    }

    private var metalCacheStops: [Int] {
        isPhone8GB ? [16, 32, 64] : [16, 32, 64, 128]
    }

    private var idleSleepStops: [Int] { [30, 60, 300, 0] }

    private var needsRootfsSetup: Bool {
        snap.isSupported && (snap.state == .imageMissing || store.installedImageList.isEmpty)
    }

    private var hasActiveWork: Bool {
        !snap.activePTYs.filter({ !$0.exited }).isEmpty
            || store.acp.snapshot.isActive
            || store.activities.contains(where: \.running)
    }

    private var hasPendingVMRestart: Bool {
        snap.state.isReady && (desiredMemoryCapMB != snap.memoryCapMB || desiredProfile != snap.profile)
    }

    private var selectedMLXDescriptor: LocalModelDescriptor? {
        guard model.settings.unkernelLLMPreset == .onDeviceMLX else { return nil }
        let id = model.settings.localModelSelectedID
        return model.localModels.snapshot.item(for: id)?.descriptor
    }

    private var memoryBudget: RuntimeDualMemoryBudget {
        RuntimeDualMemoryBudget.compute(
            snap: snap,
            llm: llm,
            preset: model.settings.unkernelLLMPreset,
            descriptor: selectedMLXDescriptor,
            device: device,
            contextCap: model.settings.localModelFxContextCap,
            metalCacheLimitMB: model.settings.localModelMetalCacheLimitMB,
            desiredVMRamMB: desiredMemoryCapMB
        )
    }

    private var activePreset: RuntimeResourcePreset? {
        RuntimeResourcePreset.matching(
            vmRamMB: desiredMemoryCapMB,
            profile: desiredProfile,
            contextCap: model.settings.localModelFxContextCap,
            metalCacheMB: model.settings.localModelMetalCacheLimitMB,
            isPhone8GB: isPhone8GB
        )
    }

    private var shouldShowGuardrail: Bool {
        lifecycle.memoryPressure
            || lifecycle.thermal == .serious
            || lifecycle.thermal == .critical
            || memoryBudget.appRatio > 0.85
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                headerRow

                if needsRootfsSetup {
                    TerminalRootfsSetupCard(model: model, compact: true)
                }

                if shouldShowGuardrail {
                    guardrailBanner(budget: memoryBudget)
                }

                commandHeroCard(budget: memoryBudget)

                localModelAccordion

                slidersAndLimitsAccordion

                vmAndJitAccordion

                if let statusError {
                    Text(statusError)
                        .font(CobaltType.captionSmall)
                        .foregroundStyle(CobaltColor.errorText)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let smokeReport {
                    smokeSummaryCard(smokeReport)
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .padding(12)
        }
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
        .background(CobaltColor.bg)
        .task {
            model.localModels.startObserving()
            await store.refreshInstalledImages()
        }
        .task {
            while !Task.isCancelled {
                await store.refreshStats()
                try? await Task.sleep(for: .seconds(3))
            }
        }
        .sheet(isPresented: $showModelPicker) {
            LocalModelPickerView(model: model)
        }
        .confirmationDialog(
            "restart linux vm?",
            isPresented: $confirmRestart,
            titleVisibility: .visible
        ) {
            Button(hasPendingVMRestart ? "apply & restart vm (\(desiredMemoryCapMB) mb)" : "restart vm (reclaim ram)", role: .destructive) {
                Task { await runRestart() }
            }
            Button("cancel", role: .cancel) {}
        } message: {
            Text("open shells, active fx chats, and running mcp commands will be interrupted to apply vm resource limits.")
        }
    }

    // MARK: - Compact Header

    private var headerRow: some View {
        HStack(alignment: .center, spacing: 8) {
            Circle()
                .fill(stateColor)
                .frame(width: 8, height: 8)

            VStack(alignment: .leading, spacing: 1) {
                Text("runtime inspector")
                    .font(CobaltType.bodySemibold)
                    .foregroundStyle(CobaltColor.text)
                    .lineLimit(1)
                Text("\(stateDisplayLabel) · \(snap.profile.rawValue) · \(snap.memoryCapMB)m")
                    .font(CobaltType.badge)
                    .foregroundStyle(CobaltColor.caption)
                    .monospacedDigit()
                    .lineLimit(1)
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            thermalBadge

            if let onDismiss {
                CloseButton(cancels: true, action: onDismiss)
            }
        }
    }

    private var thermalBadge: some View {
        let (label, color): (String, Color) = {
            if lifecycle.memoryPressure { return ("low ram", CobaltColor.errorText) }
            switch lifecycle.thermal {
            case .critical: return ("hot", CobaltColor.errorText)
            case .serious: return ("warm", CobaltColor.collection)
            case .fair: return ("fair", CobaltColor.collection)
            case .nominal: return (lifecycle.isLowPowerMode ? "low pwr" : "nominal", lifecycle.isLowPowerMode ? CobaltColor.collection : CobaltColor.success)
            @unknown default: return ("nominal", CobaltColor.success)
            }
        }()

        return HStack(spacing: 4) {
            Circle()
                .fill(color)
                .frame(width: 5, height: 5)
            Text(label)
                .font(CobaltType.badge)
                .foregroundStyle(color)
                .lineLimit(1)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(color.opacity(0.14), in: Capsule())
    }

    // MARK: - Thermal / Jetsam Guardrail Card

    private func guardrailBanner(budget: RuntimeDualMemoryBudget) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(CobaltColor.collection)
                Text(lifecycle.memoryPressure || budget.appRatio > 0.85 ? "jetsam headroom tight" : "device thermal elevated")
                    .font(CobaltType.caption)
                    .foregroundStyle(CobaltColor.collection)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(String(format: "%.1fg free", budget.appHeadroomGB))
                    .font(CobaltType.badge)
                    .foregroundStyle(CobaltColor.text)
                    .monospacedDigit()
            }

            Text("step down to eco or unload resident mlx weights to avoid an ios jetsam kill.")
                .font(CobaltType.badge)
                .foregroundStyle(CobaltColor.text)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 6) {
                Button {
                    applyPreset(.eco)
                } label: {
                    Text("step down to eco")
                        .font(CobaltType.badge)
                        .foregroundStyle(CobaltColor.onText)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .background(CobaltColor.circle, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)

                if llm.mlxStatus.loadedInMemory {
                    Button {
                        Task { await runUnloadMLX() }
                    } label: {
                        Text("unload mlx")
                            .font(CobaltType.badge)
                            .foregroundStyle(CobaltColor.errorText)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .background(CobaltColor.error.opacity(0.16), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(working)
                }
            }
        }
        .padding(10)
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .background(CobaltColor.collectionBack, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(CobaltColor.collection.opacity(0.45), lineWidth: 1)
        )
    }

    // MARK: - Hero Command Card (Presets + Dual-Process Jetsam + Staged VM Banner)

    private func commandHeroCard(budget: RuntimeDualMemoryBudget) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                Label("power & resource tier", systemImage: "gauge.with.dots.needle.67percent")
                    .font(CobaltType.badge)
                    .foregroundStyle(CobaltColor.caption)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(String(format: "%.2fg free", budget.appHeadroomGB))
                    .font(CobaltType.badge)
                    .foregroundStyle(budget.appRatio > 0.85 ? CobaltColor.errorText : CobaltColor.success)
                    .monospacedDigit()
                    .lineLimit(1)
            }

            // 3-way preset strip using HStack (Rule 15: never odd-column LazyVGrid)
            HStack(spacing: 6) {
                ForEach(RuntimeResourcePreset.allCases, id: \.self) { preset in
                    let isSelected = activePreset == preset
                    Button {
                        applyPreset(preset)
                    } label: {
                        VStack(spacing: 2) {
                            Text(preset.title)
                                .font(CobaltType.captionSmall)
                                .fontWeight(.semibold)
                                .foregroundStyle(isSelected ? CobaltColor.onText : CobaltColor.text)
                                .lineLimit(1)
                            Text(preset.subtitle(isPhone8GB: isPhone8GB))
                                .font(CobaltType.badge)
                                .foregroundStyle(isSelected ? CobaltColor.onText.opacity(0.75) : CobaltColor.caption)
                                .monospacedDigit()
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        }
                        .frame(minWidth: 0, maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .padding(.horizontal, 4)
                        .background(
                            isSelected ? CobaltColor.circle : CobaltColor.row,
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(isSelected ? Color.clear : CobaltColor.hairline, lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("runtime.preset.\(preset.rawValue)")
                }
            }

            // Dual-Process Jetsam Bars
            VStack(alignment: .leading, spacing: 6) {
                // Process 1: Cobalt App + MLX Metal
                HStack(spacing: 6) {
                    Text("cobalt app")
                        .font(CobaltType.badge)
                        .foregroundStyle(CobaltColor.caption)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(String(format: "%.2fg / %.1fg", budget.appTotalGB, budget.appCeilingGB))
                        .font(CobaltType.badge)
                        .foregroundStyle(budget.appRatio > 0.85 ? CobaltColor.errorText : (budget.appRatio > 0.72 ? CobaltColor.collection : CobaltColor.text))
                        .monospacedDigit()
                        .lineLimit(1)
                }

                GeometryReader { geo in
                    let w = max(1, geo.size.width)
                    HStack(spacing: 1.5) {
                        RoundedRectangle(cornerRadius: 3)
                            .fill(Color.gray.opacity(0.65))
                            .frame(width: max(2, w * min(1, budget.appBaseGB / budget.appCeilingGB)))
                        if budget.mlxWeightsGB > 0.01 {
                            RoundedRectangle(cornerRadius: 3)
                                .fill(CobaltColor.collectionSet)
                                .frame(width: max(2, w * min(1, budget.mlxWeightsGB / budget.appCeilingGB)))
                        }
                        if budget.mlxKVGB > 0.01 {
                            RoundedRectangle(cornerRadius: 3)
                                .fill(CobaltColor.collection)
                                .frame(width: max(2, w * min(1, budget.mlxKVGB / budget.appCeilingGB)))
                        }
                        if budget.metalCacheGB > 0.005 {
                            RoundedRectangle(cornerRadius: 3)
                                .fill(CobaltColor.linkBlue)
                                .frame(width: max(2, w * min(1, budget.metalCacheGB / budget.appCeilingGB)))
                        }
                        Spacer(minLength: 0)
                    }
                }
                .frame(height: 6)
                .background(CobaltColor.elevated, in: Capsule())
                .clipShape(Capsule())

                // Compact 2-row wrapping legend (never overflows horizontally)
                HStack(spacing: 8) {
                    legendDot(String(format: "app %.2fg", budget.appBaseGB), color: .gray)
                    legendDot(String(format: "mlx %.2fg", budget.mlxWeightsGB), color: CobaltColor.collectionSet)
                    if budget.mlxKVGB > 0.01 {
                        legendDot(String(format: "kv %.2fg", budget.mlxKVGB), color: CobaltColor.collection)
                    }
                    Spacer(minLength: 0)
                }

                Divider().overlay(CobaltColor.hairline)

                // Process 2: Unkernel WebContent VM
                HStack(spacing: 6) {
                    Text("unkernel vm")
                        .font(CobaltType.badge)
                        .foregroundStyle(CobaltColor.caption)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text("\(snap.ramMB)m / \(snap.memoryCapMB)m cap")
                        .font(CobaltType.badge)
                        .foregroundStyle(CobaltColor.text)
                        .monospacedDigit()
                        .lineLimit(1)
                }

                let vmBarColor: Color = budget.vmRatio > 0.75 ? CobaltColor.errorText : (budget.vmRatio > 0.5 ? CobaltColor.collection : CobaltColor.success)
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(CobaltColor.elevated)
                        Capsule()
                            .fill(vmBarColor)
                            .frame(width: max(4, geo.size.width * min(1.0, budget.vmRatio)))
                    }
                }
                .frame(height: 5)

                HStack(spacing: 6) {
                    Text("1.5g vm ceiling · separate proc")
                        .font(CobaltType.badge)
                        .foregroundStyle(CobaltColor.caption)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                    Spacer(minLength: 4)
                    Text(device.chipLabel)
                        .font(CobaltType.badge)
                        .foregroundStyle(CobaltColor.caption)
                        .lineLimit(1)
                }
            }

            if hasPendingVMRestart {
                stagedVMRestartBanner
            }
        }
        .padding(11)
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .background(CobaltColor.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(CobaltColor.hairline, lineWidth: 1)
        )
    }

    private var stagedVMRestartBanner: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text("vm changes staged")
                    .font(CobaltType.badge)
                    .fontWeight(.semibold)
                    .foregroundStyle(CobaltColor.collection)
                Text("\(snap.memoryCapMB)m → \(desiredMemoryCapMB)m · \(desiredProfile.rawValue)")
                    .font(CobaltType.badge)
                    .foregroundStyle(CobaltColor.text)
                    .monospacedDigit()
                    .lineLimit(1)
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            Button {
                if hasActiveWork {
                    confirmRestart = true
                } else {
                    Task { await runRestart() }
                }
            } label: {
                Text("restart vm")
                    .font(CobaltType.badge)
                    .fontWeight(.semibold)
                    .foregroundStyle(CobaltColor.onText)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(CobaltColor.circle, in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(working)
            .accessibilityIdentifier("runtime.staged.restart")
        }
        .padding(9)
        .background(CobaltColor.collectionBack, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(CobaltColor.collection.opacity(0.45), lineWidth: 1)
        )
    }

    // MARK: - Accordion 1: Local Model (Live Telemetry + Error Recovery)

    private var localModelAccordion: some View {
        let preset = model.settings.unkernelLLMPreset
        let statusText = localModelSummaryTag(preset: preset)

        return RuntimeAccordionCard(
            title: "local model",
            systemImage: "sparkles",
            badgeText: statusText.label,
            badgeColor: statusText.color,
            isExpanded: $modelSectionExpanded
        ) {
            VStack(alignment: .leading, spacing: 8) {
                if let rawErr = llm.lastError, !rawErr.isEmpty {
                    llmErrorRecoveryCard(rawError: rawErr)
                }

                Text(TerminalLLMStatusFormatter.detailedLabel(preset: preset, status: llm))
                    .font(CobaltType.captionSmall)
                    .foregroundStyle(CobaltColor.text)
                    .fixedSize(horizontal: false, vertical: true)

                if preset == .onDeviceMLX {
                    mlxTelemetryGrid
                }

                HStack(spacing: 8) {
                    if llm.running, llm.port > 0 {
                        Text("loopback :\(llm.port)")
                            .font(CobaltType.badge)
                            .foregroundStyle(CobaltColor.caption)
                            .monospacedDigit()
                    }
                    if llm.requestsServed > 0 {
                        Text("\(llm.requestsServed) \(llm.requestsServed == 1 ? "req" : "reqs")")
                            .font(CobaltType.badge)
                            .foregroundStyle(CobaltColor.caption)
                            .monospacedDigit()
                    }
                    Spacer(minLength: 0)
                }

                // Action row
                HStack(spacing: 6) {
                    if preset == .onDeviceMLX, llm.mlxStatus.ready {
                        if llm.mlxStatus.loadedInMemory {
                            Button {
                                Task { await runUnloadMLX() }
                            } label: {
                                Text("unload weights")
                                    .font(CobaltType.badge)
                                    .fontWeight(.semibold)
                                    .foregroundStyle(CobaltColor.collection)
                                    .frame(minWidth: 0, maxWidth: .infinity)
                                    .padding(.vertical, 7)
                                    .background(CobaltColor.collectionBack, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .disabled(working)
                            .accessibilityIdentifier("runtime.mlx.unload")
                        } else {
                            Button {
                                Task { await runPreloadMLX() }
                            } label: {
                                Text("preload")
                                    .font(CobaltType.badge)
                                    .fontWeight(.semibold)
                                    .foregroundStyle(CobaltColor.onText)
                                    .frame(minWidth: 0, maxWidth: .infinity)
                                    .padding(.vertical, 7)
                                    .background(CobaltColor.circle, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .disabled(working)
                            .accessibilityIdentifier("runtime.mlx.preload")
                        }

                        Button {
                            Task { await runClearMetalCache() }
                        } label: {
                            Text("trim cache")
                                .font(CobaltType.badge)
                                .foregroundStyle(CobaltColor.text)
                                .frame(minWidth: 0, maxWidth: .infinity)
                                .padding(.vertical, 7)
                                .background(CobaltColor.row, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(CobaltColor.hairline, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                        .disabled(working)
                    }

                    Button {
                        showModelPicker = true
                    } label: {
                        Text("models…")
                            .font(CobaltType.badge)
                            .foregroundStyle(CobaltColor.linkBlue)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(CobaltColor.linkBlue.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("runtime.mlx.manage")
                }
            }
        }
    }

    private var mlxTelemetryGrid: some View {
        let tel = llm.mlxStatus.telemetry
        let columns = DuoGrid.fixedGridItems(compact: 2, regular: 2, spacing: 6, sizeClass: sizeClass)
        let activeStr = tel.metalActiveBytes > 0
            ? formatBytesCompact(tel.metalActiveBytes)
            : (llm.mlxStatus.loadedInMemory ? "resident" : "0 mb")
        let cacheStr = "\(model.settings.localModelMetalCacheLimitMB)m"
        let kvUsedStr = tel.lastTotalTokens > 0
            ? String(format: "%.1fk", Double(tel.lastTotalTokens) / 1000.0)
            : "0"
        let kvCapStr = "\(max(1, llm.mlxStatus.contextWindow / 1024))k"

        return LazyVGrid(columns: columns, spacing: 6) {
            statCell("metal / cap", "\(activeStr) / \(cacheStr)")
            statCell("last kv / cap", "\(kvUsedStr) / \(kvCapStr)")
        }
    }

    private func llmErrorRecoveryCard(rawError: String) -> some View {
        let kind = RuntimeLLMErrorKind.classify(rawError)

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.octagon.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(CobaltColor.errorText)
                Text(kind.headline)
                    .font(CobaltType.captionSmall)
                    .fontWeight(.semibold)
                    .foregroundStyle(CobaltColor.errorText)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button {
                    Task { await store.clearLLMError() }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(CobaltColor.caption)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
            }

            Text(kind.advice)
                .font(CobaltType.badge)
                .foregroundStyle(CobaltColor.text)
                .fixedSize(horizontal: false, vertical: true)

            Button {
                withAnimation(Motion.card) { expandRawLLMError.toggle() }
            } label: {
                Text(expandRawLLMError ? rawError.lowercased() : "\(rawError.lowercased())")
                    .font(CobaltType.badge)
                    .foregroundStyle(CobaltColor.errorText)
                    .lineLimit(expandRawLLMError ? nil : 2)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)

            HStack(spacing: 6) {
                Button {
                    Task {
                        await model.selectLocalModel(LocalModelCatalog.appleBuiltInID)
                        await store.clearLLMError()
                        shell.showStatus("switched to apple on-device")
                    }
                } label: {
                    Text("use apple model")
                        .font(CobaltType.badge)
                        .fontWeight(.semibold)
                        .foregroundStyle(CobaltColor.onText)
                        .frame(minWidth: 0, maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .background(CobaltColor.circle, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)

                if kind == .chatTemplate {
                    Button {
                        model.settings.localModelFxDisableThinking = true
                        Task {
                            await model.syncUnkernelLLMSettings()
                            await store.clearLLMError()
                            shell.showStatus("thinking disabled for fx")
                        }
                    } label: {
                        Text("no-think fix")
                            .font(CobaltType.badge)
                            .foregroundStyle(CobaltColor.text)
                            .frame(minWidth: 0, maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .background(CobaltColor.row, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(.plain)
                } else {
                    Button {
                        Pasteboard.copy(rawError)
                        shell.showStatus("error copied")
                    } label: {
                        Text("copy trace")
                            .font(CobaltType.badge)
                            .foregroundStyle(CobaltColor.text)
                            .frame(minWidth: 0, maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .background(CobaltColor.row, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(9)
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .background(CobaltColor.error.opacity(0.13), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(CobaltColor.errorText.opacity(0.35), lineWidth: 1)
        )
    }

    // MARK: - Accordion 2: Native Stepped Sliders & Limits

    private var slidersAndLimitsAccordion: some View {
        RuntimeAccordionCard(
            title: "sliders & limits",
            systemImage: "slider.horizontal.3",
            badgeText: "\(desiredMemoryCapMB)m · \(model.settings.localModelFxContextCap / 1024)k",
            badgeColor: hasPendingVMRestart ? CobaltColor.collection : CobaltColor.caption,
            isExpanded: $scalingSectionExpanded
        ) {
            VStack(alignment: .leading, spacing: 10) {
                // 1. VM RAM Cap — Native Stepped Slider
                RuntimeSliderRow(
                    title: "vm ram cap",
                    valueText: "\(desiredMemoryCapMB) mb",
                    applyTag: "vm restart",
                    applyTagColor: CobaltColor.collection,
                    lowLabel: "\(vmRamStops.first ?? 256) mb",
                    highLabel: "\(vmRamStops.last ?? 768) mb",
                    tint: CobaltColor.collection,
                    index: vmRamIndexBinding,
                    stopCount: vmRamStops.count
                )

                Divider().overlay(CobaltColor.hairline)

                // 2. MLX Context Cap — Native Stepped Slider
                RuntimeSliderRow(
                    title: "mlx context cap",
                    valueText: "\(model.settings.localModelFxContextCap / 1024)k kv",
                    applyTag: "live",
                    applyTagColor: CobaltColor.success,
                    lowLabel: "\((contextStops.first ?? 4096) / 1024)k safe",
                    highLabel: "\((contextStops.last ?? 16384) / 1024)k max",
                    tint: CobaltColor.linkBlue,
                    index: contextCapIndexBinding,
                    stopCount: contextStops.count
                )

                Divider().overlay(CobaltColor.hairline)

                // 3. Metal Cache Limit — Native Stepped Slider
                RuntimeSliderRow(
                    title: "metal cache cap",
                    valueText: "\(model.settings.localModelMetalCacheLimitMB) mb",
                    applyTag: "live",
                    applyTagColor: CobaltColor.success,
                    lowLabel: "\(metalCacheStops.first ?? 16) mb",
                    highLabel: "\(metalCacheStops.last ?? 128) mb",
                    tint: CobaltColor.linkBlue,
                    index: metalCacheIndexBinding,
                    stopCount: metalCacheStops.count
                )

                Divider().overlay(CobaltColor.hairline)

                // 4. VM Idle Auto-Sleep — Native Stepped Slider
                RuntimeSliderRow(
                    title: "vm idle sleep",
                    valueText: formatIdleSleep(model.settings.unkernelIdleSleepSeconds),
                    applyTag: "live",
                    applyTagColor: CobaltColor.success,
                    lowLabel: "30s",
                    highLabel: "never",
                    tint: CobaltColor.text,
                    index: idleSleepIndexBinding,
                    stopCount: idleSleepStops.count
                )

                Divider().overlay(CobaltColor.hairline)

                // Rootfs Profile Segmented Picker
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Text("rootfs profile")
                            .font(CobaltType.captionSmall)
                            .fontWeight(.semibold)
                            .foregroundStyle(CobaltColor.text)
                        Spacer(minLength: 4)
                        Text("vm restart")
                            .font(CobaltType.badge)
                            .foregroundStyle(CobaltColor.collection)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(CobaltColor.collectionBack, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                    }
                    Picker("rootfs profile", selection: profileBinding) {
                        Text("workbench").tag(UnkernelProfile.workbench)
                        Text("full").tag(UnkernelProfile.full)
                    }
                    .pickerStyle(.segmented)
                    .controlSize(.small)
                }

                Divider().overlay(CobaltColor.hairline)

                // Compact Live Toggles
                VStack(spacing: 6) {
                    Toggle(isOn: Binding(
                        get: { model.settings.unkernelKeepScreenAwake },
                        set: { model.settings.unkernelKeepScreenAwake = $0 }
                    )) {
                        Text("keep screen awake")
                            .font(CobaltType.captionSmall)
                            .foregroundStyle(CobaltColor.text)
                    }
                    .controlSize(.small)

                    Toggle(isOn: Binding(
                        get: { model.settings.localModelEvictOnBackground },
                        set: { next in
                            model.settings.localModelEvictOnBackground = next
                            Task { await model.syncUnkernelLLMSettings() }
                        }
                    )) {
                        Text("evict mlx in background")
                            .font(CobaltType.captionSmall)
                            .foregroundStyle(CobaltColor.text)
                    }
                    .controlSize(.small)

                    Toggle(isOn: Binding(
                        get: { model.settings.localModelFxDisableThinking },
                        set: { next in
                            model.settings.localModelFxDisableThinking = next
                            Task { await model.syncUnkernelLLMSettings() }
                        }
                    )) {
                        Text("disable thinking for fx")
                            .font(CobaltType.captionSmall)
                            .foregroundStyle(CobaltColor.text)
                    }
                    .controlSize(.small)
                }
            }
        }
    }

    // MARK: - Accordion 3: Wasm JIT, Guest Services, Images & VM Actions

    private var vmAndJitAccordion: some View {
        let jit = snap.jitStats
        let columns = DuoGrid.fixedGridItems(compact: 2, regular: 2, spacing: 6, sizeClass: sizeClass)

        return RuntimeAccordionCard(
            title: "wasm jit & vm",
            systemImage: "cpu",
            badgeText: jit.enabled ? "\(jit.compiled) compiled" : "idle",
            badgeColor: jit.enabled ? CobaltColor.success : CobaltColor.caption,
            isExpanded: $vmSectionExpanded
        ) {
            VStack(alignment: .leading, spacing: 10) {
                if let kernel = snap.kernelVersion, !kernel.isEmpty {
                    Text(kernel.lowercased())
                        .font(CobaltType.badge)
                        .foregroundStyle(CobaltColor.caption)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                LazyVGrid(columns: columns, spacing: 6) {
                    statCell("compiled", "\(jit.compiled)")
                    statCell("retained", "\(jit.retained)")
                    statCell("gc nudges", "\(jit.gcNudges)")
                    statCell("live / max", "\(jit.live) / \(jit.maxLive)")
                }

                // Guest services
                VStack(alignment: .leading, spacing: 5) {
                    Text("guest services")
                        .font(CobaltType.badge)
                        .foregroundStyle(CobaltColor.caption)
                    if snap.services.runningServices.isEmpty && !snap.services.helperReady {
                        Text("no services running yet")
                            .font(CobaltType.badge)
                            .foregroundStyle(CobaltColor.caption)
                    } else {
                        let names = snap.services.runningServices.isEmpty ? ["helper"] : snap.services.runningServices
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(names, id: \.self) { name in
                                    Text(name.lowercased())
                                        .font(CobaltType.pill)
                                        .foregroundStyle(CobaltColor.success)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3)
                                        .background(CobaltColor.row, in: Capsule())
                                }
                            }
                        }
                    }
                }

                // Installed images
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text("installed .erofs images")
                            .font(CobaltType.badge)
                            .foregroundStyle(CobaltColor.caption)
                        Spacer()
                        Button {
                            Task { await store.refreshInstalledImages() }
                        } label: {
                            Label("refresh", systemImage: Symbol.retry)
                                .labelStyle(.iconOnly)
                                .font(.system(size: 11))
                                .foregroundStyle(CobaltColor.caption)
                                .frame(minWidth: 26, minHeight: 26)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }

                    if store.installedImageList.isEmpty {
                        Text("no .erofs rootfs images installed yet")
                            .font(CobaltType.badge)
                            .foregroundStyle(CobaltColor.collection)
                    } else {
                        ForEach(store.installedImageList) { img in
                            HStack(spacing: 6) {
                                Text(img.name)
                                    .font(CobaltType.badge)
                                    .foregroundStyle(CobaltColor.text)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer(minLength: 4)
                                Text(Copy.storage(img.bytes))
                                    .font(CobaltType.badge)
                                    .foregroundStyle(CobaltColor.caption)
                                    .monospacedDigit()
                            }
                        }
                    }
                }

                // VM Lifecycle Actions
                VStack(spacing: 6) {
                    if !snap.state.isReady && !needsRootfsSetup {
                        Button {
                            Task { await runBoot() }
                        } label: {
                            Label("boot vm", systemImage: "play.fill")
                        }
                        .buttonStyle(.cobaltPrimary())
                        .disabled(working || !snap.isSupported)
                    }

                    HStack(spacing: 6) {
                        Button {
                            Task { await runSmoke() }
                        } label: {
                            Label(working ? "running…" : "smoke test", systemImage: "checkmark.shield")
                                .font(CobaltType.badge)
                                .foregroundStyle(CobaltColor.text)
                                .frame(minWidth: 0, maxWidth: .infinity)
                                .padding(.vertical, 8)
                                .background(CobaltColor.row, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(CobaltColor.hairline, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                        .disabled(working || !snap.isSupported || needsRootfsSetup)

                        Button {
                            if hasActiveWork {
                                confirmRestart = true
                            } else {
                                Task { await runRestart() }
                            }
                        } label: {
                            Label("restart vm", systemImage: Symbol.retry)
                                .font(CobaltType.badge)
                                .foregroundStyle(CobaltColor.errorText)
                                .frame(minWidth: 0, maxWidth: .infinity)
                                .padding(.vertical, 8)
                                .background(CobaltColor.error.opacity(0.14), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .disabled(working || !snap.isSupported || needsRootfsSetup)
                    }
                }
            }
        }
    }

    // MARK: - Slider & Picker Bindings

    private var vmRamIndexBinding: Binding<Double> {
        let stops = vmRamStops
        return Binding(
            get: { Double(nearestIndex(of: desiredMemoryCapMB, in: stops)) },
            set: { next in
                let idx = max(0, min(stops.count - 1, Int(next.rounded())))
                let mb = stops[idx]
                guard mb != model.settings.effectiveUnkernelMemoryCapMB else { return }
                model.settings.unkernelMemoryCapMB = mb
                Task { await store.setPreferredMemoryCapMB(mb) }
            }
        )
    }

    private var contextCapIndexBinding: Binding<Double> {
        let stops = contextStops
        return Binding(
            get: { Double(nearestIndex(of: model.settings.localModelFxContextCap, in: stops)) },
            set: { next in
                let idx = max(0, min(stops.count - 1, Int(next.rounded())))
                let cap = stops[idx]
                guard cap != model.settings.localModelFxContextCap else { return }
                model.settings.localModelFxContextCap = cap
                Task { await model.syncUnkernelLLMSettings() }
            }
        )
    }

    private var metalCacheIndexBinding: Binding<Double> {
        let stops = metalCacheStops
        return Binding(
            get: { Double(nearestIndex(of: model.settings.localModelMetalCacheLimitMB, in: stops)) },
            set: { next in
                let idx = max(0, min(stops.count - 1, Int(next.rounded())))
                let mb = stops[idx]
                guard mb != model.settings.localModelMetalCacheLimitMB else { return }
                model.settings.localModelMetalCacheLimitMB = mb
                Task { await model.syncUnkernelLLMSettings() }
            }
        )
    }

    private var idleSleepIndexBinding: Binding<Double> {
        let stops = idleSleepStops
        return Binding(
            get: {
                let current = model.settings.unkernelIdleSleepSeconds
                if current <= 0 { return Double(stops.count - 1) }
                if let exact = stops.firstIndex(of: current) { return Double(exact) }
                // Nearest non-zero stop
                let finite = Array(stops.dropLast())
                return Double(nearestIndex(of: current, in: finite))
            },
            set: { next in
                let idx = max(0, min(stops.count - 1, Int(next.rounded())))
                let secs = stops[idx]
                guard secs != model.settings.unkernelIdleSleepSeconds else { return }
                model.settings.unkernelIdleSleepSeconds = secs
                Task { await store.setIdleTimeoutSeconds(secs) }
            }
        )
    }

    private var profileBinding: Binding<UnkernelProfile> {
        Binding(
            get: { model.settings.unkernelProfile },
            set: { next in
                guard next != model.settings.unkernelProfile else { return }
                model.settings.unkernelProfile = next
                if !snap.state.isReady {
                    Task { await store.setPreferredProfile(next) }
                }
            }
        )
    }

    // MARK: - Helpers & Actions

    private func statCell(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(CobaltType.badge)
                .foregroundStyle(CobaltColor.caption)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
            Text(value)
                .font(CobaltType.captionSmall)
                .fontWeight(.semibold)
                .foregroundStyle(CobaltColor.text)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(CobaltColor.row, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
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
                .lineLimit(1)
        }
    }

    private func smokeSummaryCard(_ report: UnkernelSmokeReport) -> some View {
        VStack(alignment: .leading, spacing: 6) {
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
                        .foregroundStyle(CobaltColor.caption)
                        .monospacedDigit()
                }
            }

            ForEach(report.checks) { check in
                HStack(spacing: 6) {
                    Image(systemName: check.ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(check.ok ? CobaltColor.success : CobaltColor.errorText)
                    Text(check.title.lowercased())
                        .font(CobaltType.captionSmall)
                        .foregroundStyle(CobaltColor.text)
                        .lineLimit(1)
                    Spacer()
                    Text(check.headline.lowercased())
                        .font(CobaltType.badge)
                        .foregroundStyle(CobaltColor.caption)
                        .monospacedDigit()
                        .lineLimit(1)
                }
            }

            if let err = report.error, !err.isEmpty {
                Text(err.lowercased())
                    .font(CobaltType.captionSmall)
                    .foregroundStyle(CobaltColor.errorText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(11)
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .background(CobaltColor.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func localModelSummaryTag(preset: UnkernelLLMProviderPreset) -> (label: String, color: Color) {
        if let err = llm.lastError, !err.isEmpty {
            return ("error", CobaltColor.errorText)
        }
        switch preset {
        case .onDeviceMLX:
            let tel = llm.mlxStatus.telemetry
            switch tel.phase {
            case .loading:
                return ("loading…", CobaltColor.collectionSet)
            case .generating:
                if let tps = tel.lastTokensPerSecond {
                    return (String(format: "%.1f t/s", tps), CobaltColor.success)
                }
                return ("streaming", CobaltColor.success)
            case .resident:
                if let tps = tel.lastTokensPerSecond {
                    return (String(format: "resident · %.1f t/s", tps), CobaltColor.success)
                }
                return ("resident", CobaltColor.success)
            case .error:
                return ("error", CobaltColor.errorText)
            case .unloaded, .evicted:
                return (llm.mlxStatus.ready ? "on disk" : "unset", CobaltColor.caption)
            }
        case .appleLocal:
            return (llm.appleStatus.available ? "daemon · 0m" : "unavailable", llm.appleStatus.available ? CobaltColor.success : CobaltColor.collection)
        case .macLan:
            return (llm.lanBaseURL != nil ? "lan" : "unset", llm.lanBaseURL != nil ? CobaltColor.success : CobaltColor.collection)
        case .cloud:
            return ("cloud", CobaltColor.linkBlue)
        }
    }

    private var stateDisplayLabel: String {
        switch snap.state {
        case .imageMissing: "setup needed"
        case .running, .warm: "warm"
        case .booting: "booting"
        case .cold: "cold"
        case .suspended: "sleeping"
        case .throttled: "throttled"
        case .crashed: "crashed"
        case .unsupported: "unsupported"
        }
    }

    private var stateColor: Color {
        switch snap.state {
        case .running, .warm: CobaltColor.success
        case .booting, .imageMissing: CobaltColor.collection
        case .crashed, .throttled, .unsupported: CobaltColor.errorText
        case .cold, .suspended: CobaltColor.caption
        }
    }

    private func applyPreset(_ preset: RuntimeResourcePreset) {
        let cfg = preset.config(isPhone8GB: isPhone8GB)
        model.settings.unkernelMemoryCapMB = cfg.vmRamMB
        model.settings.unkernelProfile = cfg.profile
        model.settings.localModelFxContextCap = cfg.contextCap
        model.settings.localModelMetalCacheLimitMB = cfg.metalCacheMB
        model.settings.unkernelIdleSleepSeconds = cfg.idleSeconds
        model.settings.unkernelKeepScreenAwake = cfg.keepAwake

        Task {
            await store.setPreferredMemoryCapMB(cfg.vmRamMB)
            if !snap.state.isReady {
                await store.setPreferredProfile(cfg.profile)
            }
            await store.setIdleTimeoutSeconds(cfg.idleSeconds)
            await model.syncUnkernelLLMSettings()
        }
        shell.showStatus("preset '\(preset.title)' applied")
    }

    private func runBoot() async {
        working = true
        statusError = nil
        defer { working = false }
        do {
            await store.setPreferredMemoryCapMB(desiredMemoryCapMB)
            _ = try await store.boot(profile: desiredProfile, allowLanEgress: allowLanEgress)
        } catch {
            statusError = error.localizedDescription.lowercased()
        }
    }

    private func runRestart() async {
        working = true
        statusError = nil
        defer { working = false }
        do {
            _ = try await store.restart(profile: desiredProfile, memoryCapMB: desiredMemoryCapMB)
            shell.showStatus("vm restarted (\(desiredMemoryCapMB) mb)")
        } catch {
            statusError = error.localizedDescription.lowercased()
        }
    }

    private func runSmoke() async {
        working = true
        statusError = nil
        defer { working = false }
        do {
            smokeReport = try await store.runSmokeTest()
        } catch {
            statusError = error.localizedDescription.lowercased()
        }
    }

    private func runUnloadMLX() async {
        working = true
        statusError = nil
        defer { working = false }
        await store.unloadLocalModel()
        shell.showStatus("mlx weights unloaded")
    }

    private func runPreloadMLX() async {
        working = true
        statusError = nil
        defer { working = false }
        do {
            try await store.preloadLocalModel()
            shell.showStatus("mlx weights loaded")
        } catch {
            statusError = error.localizedDescription.lowercased()
        }
    }

    private func runClearMetalCache() async {
        working = true
        defer { working = false }
        await store.clearLocalModelCache()
        shell.showStatus("metal cache trimmed")
    }

    private func nearestIndex(of value: Int, in stops: [Int]) -> Int {
        guard !stops.isEmpty else { return 0 }
        var bestIdx = 0
        var bestDist = abs(stops[0] - value)
        for (idx, stop) in stops.enumerated() {
            let d = abs(stop - value)
            if d < bestDist {
                bestDist = d
                bestIdx = idx
            }
        }
        return bestIdx
    }

    private func formatIdleSleep(_ seconds: Int) -> String {
        if seconds <= 0 { return "off" }
        if seconds < 60 { return "\(seconds)s" }
        return "\(seconds / 60)m"
    }

    private func formatBytesCompact(_ bytes: UInt64) -> String {
        let gb = Double(bytes) / 1_073_741_824.0
        if gb >= 0.95 {
            return String(format: "%.2fg", gb)
        }
        let mb = Double(bytes) / 1_048_576.0
        return String(format: "%.0fm", mb)
    }
}

// MARK: - Narrow Reusable Subviews (Rule 3 Compliant)

/// Collapsible Command Rail card matching Cobalt's monochrome surface & hairline tokens.
private struct RuntimeAccordionCard<Content: View>: View {
    let title: String
    let systemImage: String
    let badgeText: String
    let badgeColor: Color
    @Binding var isExpanded: Bool
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(Motion.card) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Label(title, systemImage: systemImage)
                        .font(CobaltType.caption)
                        .foregroundStyle(CobaltColor.caption)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(badgeText)
                        .font(CobaltType.badge)
                        .foregroundStyle(badgeColor)
                        .monospacedDigit()
                        .lineLimit(1)
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(CobaltColor.caption)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                content()
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(11)
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .background(CobaltColor.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(CobaltColor.hairline, lineWidth: 1)
        )
    }
}

/// Native stepped SwiftUI `Slider` row (styled after `StageSliderRow` for iOS 26/27 Liquid Glass thumb + detents).
private struct RuntimeSliderRow: View {
    let title: String
    let valueText: String
    let applyTag: String
    let applyTagColor: Color
    let lowLabel: String
    let highLabel: String
    let tint: Color
    @Binding var index: Double
    let stopCount: Int

    var body: some View {
        let maxIndex = Double(max(1, stopCount - 1))
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(title)
                    .font(CobaltType.captionSmall)
                    .fontWeight(.semibold)
                    .foregroundStyle(CobaltColor.text)
                    .lineLimit(1)

                Text(applyTag)
                    .font(CobaltType.badge)
                    .foregroundStyle(applyTagColor)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(applyTagColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                    .lineLimit(1)

                Spacer(minLength: 4)

                Text(valueText)
                    .font(CobaltType.captionSmall)
                    .fontWeight(.semibold)
                    .foregroundStyle(CobaltColor.text)
                    .monospacedDigit()
                    .lineLimit(1)
            }
            .accessibilityHidden(true)

            Slider(value: $index, in: 0...maxIndex, step: 1)
                .tint(tint)
                .frame(minHeight: Metrics.hit)
                .accessibilityLabel(title)
                .accessibilityValue(valueText)

            HStack {
                Text(lowLabel)
                Spacer(minLength: 8)
                Text(highLabel)
            }
            .font(CobaltType.badge)
            .foregroundStyle(CobaltColor.caption)
            .monospacedDigit()
            .accessibilityHidden(true)
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Pure Value Models (Presets, Dual-Process Budget, Error Classification)

private enum RuntimeResourcePreset: String, CaseIterable, Sendable {
    case eco
    case balanced
    case max

    struct Config: Equatable, Sendable {
        let vmRamMB: Int
        let profile: UnkernelProfile
        let contextCap: Int
        let metalCacheMB: Int
        let idleSeconds: Int
        let keepAwake: Bool
    }

    var title: String {
        switch self {
        case .eco: "eco"
        case .balanced: "balanced"
        case .max: "max perf"
        }
    }

    func config(isPhone8GB: Bool) -> Config {
        switch self {
        case .eco:
            return Config(vmRamMB: 256, profile: .workbench, contextCap: 4_096, metalCacheMB: 16, idleSeconds: 30, keepAwake: false)
        case .balanced:
            return Config(vmRamMB: 512, profile: .full, contextCap: 8_192, metalCacheMB: 32, idleSeconds: 60, keepAwake: true)
        case .max:
            return Config(
                vmRamMB: isPhone8GB ? 512 : 768,
                profile: .full,
                contextCap: isPhone8GB ? 8_192 : 16_384,
                metalCacheMB: isPhone8GB ? 64 : 64,
                idleSeconds: 300,
                keepAwake: true
            )
        }
    }

    func subtitle(isPhone8GB: Bool) -> String {
        let c = config(isPhone8GB: isPhone8GB)
        return "\(c.vmRamMB)m · \(c.contextCap / 1024)k"
    }

    static func matching(
        vmRamMB: Int,
        profile: UnkernelProfile,
        contextCap: Int,
        metalCacheMB: Int,
        isPhone8GB: Bool
    ) -> RuntimeResourcePreset? {
        for preset in allCases {
            let c = preset.config(isPhone8GB: isPhone8GB)
            if c.vmRamMB == vmRamMB && c.profile == profile && c.contextCap == contextCap && c.metalCacheMB == metalCacheMB {
                return preset
            }
        }
        return nil
    }
}

private struct RuntimeDualMemoryBudget: Equatable, Sendable {
    let appBaseGB: Double
    let mlxWeightsGB: Double
    let mlxKVGB: Double
    let metalCacheGB: Double
    let appTotalGB: Double
    let appCeilingGB: Double
    let appHeadroomGB: Double
    let appRatio: Double
    let vmRatio: Double

    static func compute(
        snap: UnkernelSnapshot,
        llm: UnkernelLLMServerStatus,
        preset: UnkernelLLMProviderPreset,
        descriptor: LocalModelDescriptor?,
        device: LocalModelDeviceProfile,
        contextCap: Int,
        metalCacheLimitMB: Int,
        desiredVMRamMB: Int
    ) -> RuntimeDualMemoryBudget {
        let ceilingGB = max(1.0, device.estimatedProcessCeilingGB)
        let tel = llm.mlxStatus.telemetry
        let isMLXResident = preset == .onDeviceMLX && llm.mlxStatus.loadedInMemory

        let liveMetalActiveGB = Double(tel.metalActiveBytes) / 1_073_741_824.0
        let estWeightsGB = descriptor.map { Double($0.estimatedWeightsRAMBytes) / 1_073_741_824.0 } ?? 0
        let mlxWeightsGB: Double = isMLXResident
            ? (liveMetalActiveGB > 0.05 ? liveMetalActiveGB : estWeightsGB)
            : 0

        let kvGB: Double = {
            guard isMLXResident, let desc = descriptor else { return 0 }
            let bytes: Int64 = contextCap >= 16_384
                ? desc.estimatedKV16KBytes
                : (contextCap <= 4_096 ? desc.estimatedKV8KBytes / 2 : desc.estimatedKV8KBytes)
            return Double(bytes) / 1_073_741_824.0
        }()

        let metalCacheGB: Double = {
            guard isMLXResident else { return 0 }
            let liveCache = Double(tel.metalCacheBytes) / 1_073_741_824.0
            return liveCache > 0.002 ? liveCache : (Double(metalCacheLimitMB) / 1024.0)
        }()

        let liveFootprintGB = snap.hostFootprintMB.map { Double($0) / 1024.0 }
        let appBaseGB: Double = {
            if let fp = liveFootprintGB, fp > 0 {
                return max(0.18, fp - mlxWeightsGB - metalCacheGB)
            }
            return 0.25
        }()

        let appTotalGB = appBaseGB + mlxWeightsGB + kvGB + metalCacheGB
        let liveAvailGB = snap.jetsamLimitMB.map { Double($0) / 1024.0 }
        let headroomGB: Double = {
            if let avail = liveAvailGB, !device.isMac {
                return max(0, min(avail, ceilingGB - appTotalGB))
            }
            return max(0, ceilingGB - appTotalGB)
        }()

        let appRatio = min(1.0, appTotalGB / ceilingGB)
        let vmDenominator = 1536.0
        let vmActiveMB = snap.state.isReady ? Double(max(snap.ramMB, snap.memoryCapMB)) : Double(desiredVMRamMB)
        let vmRatio = min(1.0, vmActiveMB / vmDenominator)

        return RuntimeDualMemoryBudget(
            appBaseGB: appBaseGB,
            mlxWeightsGB: mlxWeightsGB,
            mlxKVGB: kvGB,
            metalCacheGB: metalCacheGB,
            appTotalGB: appTotalGB,
            appCeilingGB: ceilingGB,
            appHeadroomGB: headroomGB,
            appRatio: appRatio,
            vmRatio: vmRatio
        )
    }
}

private enum RuntimeLLMErrorKind: Equatable, Sendable {
    case chatTemplate
    case memory
    case unavailable
    case generic

    var headline: String {
        switch self {
        case .chatTemplate: "chat template error"
        case .memory: "not enough process memory"
        case .unavailable: "local model unavailable"
        case .generic: "local llm error"
        }
    }

    var advice: String {
        switch self {
        case .chatTemplate:
            return "model tokenizer rejected the tool or thinking template. switch to apple on-device or disable thinking."
        case .memory:
            return "free process memory is below the model footprint. unload weights or switch to apple on-device (0 mb jetsam)."
        case .unavailable:
            return "check downloaded weights in models or fall back to apple on-device."
        case .generic:
            return "tap the trace below to inspect or fall back to apple on-device."
        }
    }

    static func classify(_ raw: String) -> RuntimeLLMErrorKind {
        let lower = raw.lowercased()
        if lower.contains("jinja") || lower.contains("template") {
            return .chatTemplate
        }
        if lower.contains("memory") || lower.contains("jetsam") || lower.contains("oom") {
            return .memory
        }
        if lower.contains("unavailable") || lower.contains("missing") || lower.contains("simulator") {
            return .unavailable
        }
        return .generic
    }
}
