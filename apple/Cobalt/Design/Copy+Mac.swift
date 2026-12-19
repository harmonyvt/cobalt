#if os(macOS)
import CobaltKit
import Foundation

extension Copy {
    enum Mac {
        static func sidebarSection(_ section: ShellTabLayout.MacSection) -> String {
            switch section {
            case .media: "Media"
            case .live: "Live"
            case .tools: "Tools"
            case .activity: "Activity"
            }
        }

        static func sidebarTab(_ tab: AppTab) -> String {
            switch tab {
            case .sevenTv: "7TV"
            case .stage: "Live stage"
            case .names: "Search names"
            default: Copy.tab(tab).capitalized
            }
        }

        static let playbackLayout = "Playback layout"
        static let searchChannels = "Channel or stream link"
        static let following = "Following"
        static let favourites = "Favorites"
        static let liveNow = "Live now"
        static let noResults = "No matching channels"
        static let noFavourites = "Star a channel to find it here"
        static let clearSearch = "Clear search"
        static let addStream = "Add stream"
        static let layout = "Stream layout"
        static let pip = "PiP"
        static let pipUnavailable = "Picture in Picture needs playable video"
        static let audible = "Audio on"
    }
}
#endif
