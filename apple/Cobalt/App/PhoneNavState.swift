#if os(iOS)
import CobaltKit

// Presentation copy and SF Symbols for `CobaltKit.PhoneSlot` and `CobaltKit.LiveSegment` (the state itself lives in
// `CobaltKit/Models/PhoneNavState.swift` so navigation logic, visibility, badges and deep-link routing are unit-tested).

extension PhoneSlot {
    var title: String {
        switch self {
        case .capture: return Copy.PhoneNav.capture
        case .library: return Copy.PhoneNav.library
        case .chat: return Copy.PhoneNav.chat
        case .live: return Copy.PhoneNav.live
        case .tools: return Copy.PhoneNav.tools
        }
    }

    var symbol: String {
        switch self {
        case .capture: return Symbol.PhoneNav.capture
        case .library: return Symbol.PhoneNav.library
        case .chat: return Symbol.PhoneNav.chat
        case .live: return Symbol.PhoneNav.live
        case .tools: return Symbol.PhoneNav.tools
        }
    }
}

extension LiveSegment {
    var title: String {
        switch self {
        case .stage: return Copy.PhoneNav.liveStage
        case .twitch: return Copy.PhoneNav.liveTwitch
        case .sevenTv: return Copy.PhoneNav.liveSevenTv
        }
    }
}
#endif
