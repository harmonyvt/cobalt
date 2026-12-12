import CobaltKit
import CoreText
import SwiftUI

// Capystore Apple TV design tokens: OLED-first dark cinema aesthetic tuned for 10-foot viewing,
// sharing Capystore's palette (`apple/Cobalt/Design/Tokens.swift`) and IBM Plex Mono typeface.

extension Color {
    init(tvHex: UInt32, opacity: Double = 1) {
        self.init(
            .sRGB,
            red: Double((tvHex >> 16) & 0xff) / 255,
            green: Double((tvHex >> 8) & 0xff) / 255,
            blue: Double(tvHex & 0xff) / 255,
            opacity: opacity
        )
    }
}

enum TVColor {
    static let bg = Color(tvHex: 0x000000)
    static let surface = Color(tvHex: 0x161618)
    static let elevated = Color(tvHex: 0x242428)
    static let text = Color(tvHex: 0xF2F2F5)
    static let caption = Color(tvHex: 0x9A9AA2)
    static let border = Color(tvHex: 0x38383F)
    static let focus = Color(tvHex: 0x2F8AF9)
    static let success = Color(tvHex: 0x30BD1B)
    static let warning = Color(tvHex: 0xF0B44C)
    static let error = Color(tvHex: 0xFF5C6C)
    static let twitch = Color(tvHex: 0x9146FF)
    static let kick = Color(tvHex: 0x53FC18)
    static let youtube = Color(tvHex: 0xFF0033)

    static func slotAccent(_ slot: TwitchStreamSlot) -> Color {
        Color(tvHex: slot.darkRGB)
    }

    static func channelAccent(_ accent: TwitchChannelAccent) -> Color {
        Color(tvHex: accent.darkRGB)
    }

    static func platform(_ platform: StreamPlatform) -> Color {
        Color(tvHex: platform.brandRGB)
    }
}

enum TVFont {
    private static let regularName = "IBMPlexMono"
    private static let mediumName = "IBMPlexMono-Medium"
    private static let semiboldName = "IBMPlexMono-SemiBold"

    static func mono(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        let name: String
        switch weight {
        case .semibold, .bold, .heavy, .black:
            name = semiboldName
        case .medium:
            name = mediumName
        default:
            name = regularName
        }
        return .custom(name, size: size)
    }

    @MainActor static func registerFonts() {
        let files = ["IBMPlexMono-Regular", "IBMPlexMono-Medium", "IBMPlexMono-SemiBold"]
        for file in files {
            if let url = Bundle.main.url(forResource: file, withExtension: "ttf") {
                CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
            }
        }
    }
}

enum TVFormat {
    static func viewers(_ count: Int) -> String {
        if count >= 1_000_000 {
            return String(format: "%.1fM", Double(count) / 1_000_000)
        }
        if count >= 1_000 {
            return String(format: "%.1fK", Double(count) / 1_000)
        }
        return "\(count)"
    }
}
