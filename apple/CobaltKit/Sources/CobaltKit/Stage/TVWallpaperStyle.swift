import Foundation

// Shared Apple TV Wallpaper layout styles, live remote state, and remote control actions.
// Lives in CobaltKit so both `CobaltTV` (Apple TV) and `Cobalt` (iPhone/iPad/Mac) stay in lockstep
// over Bonjour LAN presence and remote control payloads.

public enum TVWallpaperLayoutStyle: String, Codable, Sendable, Equatable, Hashable, CaseIterable, Identifiable {
    case scatter = "scatter"
    case kenBurns = "kenBurns"
    case origami = "origami"
    case slidingPanels = "slidingPanels"
    case floatingReflections = "floatingReflections"
    case polaroid = "polaroid"
    case bento = "bento"
    case filmstrip = "filmstrip"
    case spotlightHero = "spotlightHero"
    case duoSplit = "duoSplit"
    case quadWall = "quadWall"
    case masonryWall = "masonryWall"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .scatter: "Scatter Collage"
        case .kenBurns: "Ken Burns Cinema"
        case .origami: "Origami Mosaic"
        case .slidingPanels: "Sliding Panels"
        case .floatingReflections: "Floating Cards"
        case .polaroid: "Polaroid Tabletop"
        case .bento: "Bento Showcase"
        case .filmstrip: "Filmstrip Ribbons"
        case .spotlightHero: "Spotlight Cinema"
        case .duoSplit: "Gallery Diptych"
        case .quadWall: "Quad Showcase"
        case .masonryWall: "Kinetic Masonry"
        }
    }

    public var subtitle: String {
        switch self {
        case .scatter: "Overlapping random tiles + spotlight video"
        case .kenBurns: "Slow pan & zoom full-screen crossfades"
        case .origami: "Geometric Apple TV photo wall with crisp flips"
        case .slidingPanels: "Architectural columns drifting with parallax"
        case .floatingReflections: "Drifting framed media floating over dark glass"
        case .polaroid: "Tilted instant-photo prints dropping in smoothly"
        case .bento: "Curated hero + companion cells swapping in sequence"
        case .filmstrip: "Opposing cinema rows gliding continuously"
        case .spotlightHero: "Blurred ambient backdrop + centered hero showcase"
        case .duoSplit: "Two-up split showcase with alternating swaps"
        case .quadWall: "Calm 2×2 symmetrical 4K showcase wall"
        case .masonryWall: "Edge-to-edge multi-column gallery slowly drifting"
        }
    }

    public var symbolName: String {
        switch self {
        case .scatter: "sparkles.rectangle.stack"
        case .kenBurns: "camera.metering.center.weighted"
        case .origami: "square.grid.3x2.fill"
        case .slidingPanels: "rectangle.split.3x1.fill"
        case .floatingReflections: "rectangle.on.rectangle.angled"
        case .polaroid: "photo.stack.fill"
        case .bento: "rectangle.3.group.fill"
        case .filmstrip: "film.stack.fill"
        case .spotlightHero: "play.rectangle.on.rectangle.fill"
        case .duoSplit: "rectangle.split.2x1.fill"
        case .quadWall: "square.grid.2x2.fill"
        case .masonryWall: "rectangle.grid.3x2.fill"
        }
    }

    public var usesDensity: Bool {
        self == .scatter
    }
}

public struct TVWallpaperRemoteState: Codable, Sendable, Equatable, Hashable {
    public var layout: TVWallpaperLayoutStyle
    public var isPaused: Bool
    public var isPureFullscreen: Bool
    public var spotlightSound: Bool
    public var density: Int
    public var tileSeconds: Int
    public var sourceKind: String
    public var sourceID: String?
    public var sourceLabel: String
    public var kindFilter: String
    public var poolCount: Int

    public init(
        layout: TVWallpaperLayoutStyle = .scatter,
        isPaused: Bool = false,
        isPureFullscreen: Bool = false,
        spotlightSound: Bool = false,
        density: Int = 30,
        tileSeconds: Int = 10,
        sourceKind: String = "all",
        sourceID: String? = nil,
        sourceLabel: String = "Whole Library",
        kindFilter: String = "all",
        poolCount: Int = 0
    ) {
        self.layout = layout
        self.isPaused = isPaused
        self.isPureFullscreen = isPureFullscreen
        self.spotlightSound = spotlightSound
        self.density = density
        self.tileSeconds = tileSeconds
        self.sourceKind = sourceKind
        self.sourceID = sourceID
        self.sourceLabel = sourceLabel
        self.kindFilter = kindFilter
        self.poolCount = poolCount
    }
}

public enum TVWallpaperRemoteAction: Codable, Sendable, Equatable, Hashable {
    case setLayout(TVWallpaperLayoutStyle)
    case setPaused(Bool)
    case shuffle
    case nextItem
    case setPureFullscreen(Bool)
    case setSpotlightSound(Bool)
    case setDensity(Int)
    case setTileSeconds(Int)
    case setKindFilter(String)
    case setSourceAll
    case setSourceSearch(String)
    case setSourceCollection(id: String, name: String)
    case setSourceGroup(id: String, name: String)
}
