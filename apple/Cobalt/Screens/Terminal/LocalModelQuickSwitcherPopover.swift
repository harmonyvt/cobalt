import CobaltKit
import SwiftUI

/// Compact 1-tap model & runtime switcher popover launched from the unified Terminal HUD pill.
/// Lets the user swap between Apple On-Device, any installed local MLX model, Mac LAN, or Cloud API,
/// unload resident weights, toggle MCP, open the Runtime Inspector, or manage/download models.
struct LocalModelQuickSwitcherPopover: View {
    let model: AppModel
    let onManageModels: () -> Void
    var onOpenRuntime: (() -> Void)? = nil
    var onConfigureCloud: (() -> Void)? = nil
    let onDismiss: () -> Void

    private var store: UnkernelStore { model.unkernel }
    private var snap: UnkernelSnapshot { store.snapshot }
    private var llm: UnkernelLLMServerStatus { store.llmStatus }

    private var installedItems: [LocalModelItemState] {
        model.localModels.snapshot.installedModels
    }

    private var activeDownloads: [LocalModelItemState] {
        model.localModels.snapshot.items.filter(\.isInFlight)
    }

    private var mcpStatusLabel: String {
        if snap.mcpPaused { return "mcp paused" }
        let localOn = store.localMcpStatus.running
        let relayOn = store.relaySnapshot.state == .connected
        switch (localOn, relayOn) {
        case (true, true): return "mcp · both"
        case (true, false): return "mcp · local"
        case (false, true): return "mcp · relay"
        case (false, false): return "mcp · off"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("switch model for fx")
                    .font(CobaltType.badge)
                    .foregroundStyle(CobaltColor.caption)
                Spacer()
                Text("1-tap swap")
                    .font(CobaltType.badge)
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 8)
            .padding(.top, 4)

            ForEach(installedItems) { item in
                let isSelected = item.descriptor.isBuiltIn
                    ? model.settings.unkernelLLMPreset == .appleLocal
                    : (model.settings.unkernelLLMPreset == .onDeviceMLX && model.settings.localModelSelectedID == item.id)

                Button {
                    Task {
                        await model.selectLocalModel(item.id)
                        onDismiss()
                    }
                } label: {
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.descriptor.displayName)
                                .font(CobaltType.caption)
                                .foregroundStyle(CobaltColor.text)
                            Text(item.descriptor.isBuiltIn
                                 ? "afm 3 core · 0 mb jetsam"
                                 : "\(item.descriptor.vendor) · local mlx")
                                .font(CobaltType.badge)
                                .foregroundStyle(CobaltColor.caption)
                        }
                        Spacer(minLength: 6)
                        if isSelected {
                            Image(systemName: "checkmark")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(CobaltColor.linkBlue)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(
                        isSelected ? CobaltColor.linkBlue.opacity(0.16) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                    )
                }
                .buttonStyle(.plain)
            }

            Divider().overlay(CobaltColor.hairline)

            // Mac LAN preset
            Button {
                model.settings.unkernelLLMPreset = .macLan
                Task {
                    await model.syncUnkernelLLMSettings()
                    onDismiss()
                }
            } label: {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("mac lan · \(model.settings.unkernelLANLLMModel.lowercased())")
                            .font(CobaltType.caption)
                            .foregroundStyle(CobaltColor.text)
                            .lineLimit(1)
                        Text(model.unkernel.llmStatus.lanBaseURL != nil ? "proxied via cobalt-llm.internal" : "configure url in settings")
                            .font(CobaltType.badge)
                            .foregroundStyle(CobaltColor.caption)
                    }
                    Spacer(minLength: 6)
                    if model.settings.unkernelLLMPreset == .macLan {
                        Image(systemName: "checkmark")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(CobaltColor.linkBlue)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(
                    model.settings.unkernelLLMPreset == .macLan ? CobaltColor.linkBlue.opacity(0.16) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                )
            }
            .buttonStyle(.plain)

            // Cloud preset
            let cloudStatus = model.unkernel.llmStatus.cloudStatus
            let cloudConfigured = cloudStatus.configured
            let cloudTitle = cloudConfigured
                ? "\(cloudStatus.provider.shortName) · \(TerminalLLMStatusFormatter.shortCloudModelName(cloudStatus.modelID))"
                : "cloud api · \(cloudStatus.provider.shortName)"
            let cloudSubtitle = cloudConfigured
                ? "keychain proxy · \(TerminalLLMStatusFormatter.formatCloudContext(cloudStatus.contextWindow)) ctx"
                : (cloudStatus.reason?.lowercased() ?? "add api key in settings")

            Button {
                model.settings.unkernelLLMPreset = .cloud
                Task {
                    await model.syncUnkernelLLMSettings()
                    onDismiss()
                    if !cloudConfigured {
                        onConfigureCloud?()
                    }
                }
            } label: {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(cloudTitle)
                            .font(CobaltType.caption)
                            .foregroundStyle(CobaltColor.text)
                            .lineLimit(1)
                        Text(cloudSubtitle)
                            .font(CobaltType.badge)
                            .foregroundStyle(cloudConfigured ? CobaltColor.caption : CobaltColor.linkBlue)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 6)
                    if model.settings.unkernelLLMPreset == .cloud, cloudConfigured {
                        Image(systemName: "checkmark")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(CobaltColor.linkBlue)
                    } else if !cloudConfigured {
                        Text("setup")
                            .font(CobaltType.badge)
                            .foregroundStyle(CobaltColor.linkBlue)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(
                    model.settings.unkernelLLMPreset == .cloud ? CobaltColor.linkBlue.opacity(0.16) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                )
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("terminal.fx.switchCloud")

            Divider().overlay(CobaltColor.hairline)

            // Quick VM / Weights / MCP cockpit controls
            HStack(spacing: 6) {
                Button {
                    let nextPaused = !snap.mcpPaused
                    Breadcrumbs.add("terminal.mcp_pause", ["paused": .bool(nextPaused)])
                    Task { await store.setMCPPaused(nextPaused) }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: snap.mcpPaused ? "pause.fill" : "bolt.horizontal.fill")
                            .font(.system(size: 10, weight: .semibold))
                        Text(mcpStatusLabel)
                            .font(CobaltType.badge)
                            .lineLimit(1)
                    }
                    .foregroundStyle(snap.mcpPaused ? CobaltColor.collection : CobaltColor.text)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity)
                    .background(CobaltColor.row, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("terminal.hud.mcpStatus")

                if llm.mlxStatus.loadedInMemory {
                    Button {
                        Task {
                            await model.localModels.evictLoadedWeights()
                            await store.refreshLLMStatus()
                            onDismiss()
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "eject.fill")
                                .font(.system(size: 10, weight: .semibold))
                            Text("unload")
                                .font(CobaltType.badge)
                                .lineLimit(1)
                        }
                        .foregroundStyle(CobaltColor.collection)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .background(CobaltColor.row, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("terminal.hud.unloadWeights")
                }

                if let onOpenRuntime {
                    Button {
                        onDismiss()
                        onOpenRuntime()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "cpu")
                                .font(.system(size: 10, weight: .semibold))
                            Text(snap.ramMB > 0 ? "\(snap.ramMB)m" : "vm")
                                .font(CobaltType.badge)
                                .monospacedDigit()
                                .lineLimit(1)
                        }
                        .foregroundStyle(CobaltColor.text)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .background(CobaltColor.row, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("terminal.hud.openRuntime")
                }
            }
            .padding(.horizontal, 4)

            Button {
                onDismiss()
                onManageModels()
            } label: {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("+ manage & download models…")
                            .font(CobaltType.caption)
                            .foregroundStyle(CobaltColor.linkBlue)
                        if let dl = activeDownloads.first {
                            Text("\(dl.descriptor.displayName) · \(Int((dl.downloadProgress * 100).rounded()))% in background")
                                .font(CobaltType.badge)
                                .foregroundStyle(CobaltColor.caption)
                                .monospacedDigit()
                        }
                    }
                    Spacer(minLength: 6)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(CobaltColor.linkBlue)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("terminal.fx.manageLocalModels")
        }
        .padding(8)
        .frame(minWidth: 270, maxWidth: 320)
        .background(CobaltColor.surface)
    }
}
