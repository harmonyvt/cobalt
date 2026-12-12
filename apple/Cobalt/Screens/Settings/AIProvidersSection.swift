import CobaltKit
import SwiftUI

/// Server-managed Cloud Library Chat provider & model summary shown at the top of `Settings → AI & Providers`,
/// clearly distinguished from on-device Local Linux `fx` models and Keychain BYOK keys below it.
struct CloudChatProvidersSection: View {
    let model: AppModel

    private var chatEnabled: Bool { model.capabilities.chat }
    private var info: CloudChatInfo? { model.capabilities.chatInfo }

    var body: some View {
        Section {
            HStack(spacing: 10) {
                Image(systemName: "cloud.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(chatEnabled ? ChatIdentityPalette.cloudRuntime : CobaltColor.caption)
                    .frame(width: 28, height: 28)
                    .background(
                        (chatEnabled ? ChatIdentityPalette.cloudRuntime : CobaltColor.caption).opacity(0.14),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text("cloud library chat")
                        .font(CobaltType.bodySemibold)
                        .foregroundStyle(CobaltColor.text)
                    Text(chatEnabled ? "capystore worker · d1 threads & swarms" : "off on this server")
                        .font(CobaltType.captionSmall)
                        .foregroundStyle(CobaltColor.caption)
                }

                Spacer(minLength: 6)

                Text(chatEnabled ? (info?.shortModelLabel ?? "claude") : "off")
                    .font(CobaltType.badge)
                    .foregroundStyle(chatEnabled ? ChatIdentityPalette.cloudRuntime : CobaltColor.caption)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        (chatEnabled ? ChatIdentityPalette.cloudRuntime : CobaltColor.caption).opacity(0.14),
                        in: Capsule()
                    )
            }
            .accessibilityIdentifier("settings.ai.cloudChatStatus")

            if chatEnabled {
                LabeledContent("model") {
                    Text(info?.model ?? "claude-haiku-5-5")
                        .font(CobaltType.caption)
                        .foregroundStyle(CobaltColor.caption)
                        .textSelection(.enabled)
                }

                LabeledContent("provider route") {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(ChatIdentityPalette.cloudRuntime)
                            .frame(width: 6, height: 6)
                        Text(info?.providerLabel ?? "anthropic")
                            .font(CobaltType.caption)
                            .foregroundStyle(CobaltColor.caption)
                    }
                }
            }
        } header: {
            SettingsRows.header("cloud library chat (server)")
        } footer: {
            SettingsRows.footer(
                "cloud library chat and swarms run on your capystore cloudflare worker using server credentials. "
                    + "on-device models and byok cloud api keys below power local linux fx on this device."
            )
        }
    }
}
