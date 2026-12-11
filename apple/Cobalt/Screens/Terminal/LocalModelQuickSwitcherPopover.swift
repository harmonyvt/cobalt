import CobaltKit
import SwiftUI

/// Compact 1-tap model switcher popover launched from `TerminalFxChatView`'s top context pill bar.
/// Lets the user swap between Apple On-Device, any installed local MLX model, Mac LAN, or Cloud API,
/// or jump directly to the full `LocalModelPickerView` to download/manage models.
struct LocalModelQuickSwitcherPopover: View {
    let model: AppModel
    let onManageModels: () -> Void
    let onDismiss: () -> Void

    private var installedItems: [LocalModelItemState] {
        model.localModels.snapshot.installedModels
    }

    private var activeDownloads: [LocalModelItemState] {
        model.localModels.snapshot.items.filter(\.isInFlight)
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
            Button {
                model.settings.unkernelLLMPreset = .cloud
                Task {
                    await model.syncUnkernelLLMSettings()
                    onDismiss()
                }
            } label: {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("cloud api")
                            .font(CobaltType.caption)
                            .foregroundStyle(CobaltColor.text)
                        Text("api key in /mnt/io/.fx/settings.json")
                            .font(CobaltType.badge)
                            .foregroundStyle(CobaltColor.caption)
                    }
                    Spacer(minLength: 6)
                    if model.settings.unkernelLLMPreset == .cloud {
                        Image(systemName: "checkmark")
                            .font(.system(size: 11, weight: .bold))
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

            Divider().overlay(CobaltColor.hairline)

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
