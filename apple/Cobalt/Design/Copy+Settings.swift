import CobaltKit
import Foundation

/// Copy for the settings hub (apple 04-PHASE4 4.1): the four groups the old flat list of sixteen sections was
/// regrouped into, each a page pushed from the hub. All lowercase. Its own file so the regroup never edits
/// `Copy.swift`; the strings of the sections themselves stay where they were.
extension Copy {
    enum SettingsHub {
        static let account = "account & server"
        static let downloads = "downloads & storage"
        static let media = "media & webp"
        static let ai = "ai & providers"
        static let live = "live & integrations"

        static let accountDetail = "your server, and how this device signs in"
        static let downloadsDetail = "saving, offline copies, photos and library sync"
        static let mediaDetail = "webp quality, post frames, private links and hidden posts"
        static let aiDetail = "cloud library chat, local linux fx models, byok keys and mcp"
        static let liveDetail = "power, live activity, menu bar, diagnostics and feel"

        /// The group the hub row belongs to, for voiceover: "account & server, your server, and how …".
        static func rowLabel(_ title: String, _ detail: String) -> String { "\(title), \(detail)" }
    }

    enum Power {
        static let section = "power & battery"
        static let picker = "power mode"
        static let activeTier = "active tier"

        static func option(_ preference: PowerPreference) -> String {
            preference.label
        }

        static func footer(for preference: PowerPreference) -> String {
            switch preference {
            case .auto:
                "follows ios low power mode and device thermals. ios low power mode activates extreme low power automatically."
            case .standard:
                "full stream latency, animated emotes, and effects unless device thermals or memory pressure step in."
            case .fullPower:
                "overrides battery and thermal throttling: keeps animated emotes, full stream quality, and low latency even in low power mode."
            case .lowPower:
                "pauses emote animation, relaxes chat and stream polling, and skips background telemetry uploads."
            case .extreme:
                "maximum battery savings: standard burst video, single video decoder, plain static chat, and no clip buffer."
            }
        }
    }
}
