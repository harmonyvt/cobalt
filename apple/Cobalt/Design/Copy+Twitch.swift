import CobaltKit
import Foundation

/// Copy for the twitch tab (APP-API-CONTRACT 70; all new, lowercase): the channel list, the player, the chat and the composer.
/// Plain values only, since `Cobalt/Design` is compiled into the extensions too.
extension Copy {
    enum Twitch {
        static let title = "twitch"

        // MARK: the list

        static let searchPrompt = "twitch, kick, or youtube live link"
        static let open = "watch"
        static let chatOnly = "chat only"
        static let chatOnlyShort = "chat"
        static let watchVideo = "watch stream"
        static let chatOnlySubtitle = "chat only · video off"
        static let chatOnlyHere = "chat only here"
        static let addChannel = "add channel"
        static func chatOnlyChannels(_ count: Int) -> String {
            count <= 1 ? chatOnly : "\(chatOnly) · \(count) channels"
        }
        static let yourChannel = "your channel"
        static let liveNow = "live now"
        static let following = "following"
        static let recent = "recent"
        static let noneLive = "nobody you follow is live"
        static let loading = "loading twitch…"
        static let readOnlyTitle = "watching without signing in"
        static let readOnlyBody = "connect twitch in the live stage to chat as yourself and see who you follow."
        static let scopesTitle = "connect twitch again to chat"
        static let scopesBody = "the live stage's twitch connection was made before chat. connect it once more in the live stage and chat turns on."
        static let reconnectTitle = "twitch signed you out"
        static let reconnectBody = "connect twitch again in the live stage."
        static let openStudio = "open live stage"
        static let playerSignIn = "sign in to twitch"
        static func viewers(_ n: Int) -> String {
            n >= 1000 ? String(format: "%.1fk", Double(n) / 1000).replacingOccurrences(of: ".0k", with: "k") : "\(n)"
        }
        static let live = "live"
        static let offline = "offline"
        static let streamError = "couldn't play"
        static let retry = "retry"

        // MARK: watching

        static let back = "channels"
        static let dockPlayer = "Watch while browsing"
        static let videoOnly = "Video only"
        static let mixer = "Mixer"
        static let mixerTitle = "Audio mixer"
        static let mixerFollow = "Follow focus"
        static let mixerFavor = "Favor focus"
        static let mixerEqual = "Mix all"
        static let mixerMute = "Mute all"
        static let mixerUnmute = "Unmute all"
        static let mixerSilent = "All channels muted"
        static let mixerManual = "Manual balance"
        static let mixerFollowing = "Audio follows focus"
        static func mixerSolo(_ name: String) -> String { "Solo \(name)" }
        static func mixerEndSolo(_ name: String) -> String { "End solo for \(name)" }
        static func mixerLevel(_ name: String) -> String { "\(name) mix level" }
        static let showChat = "Show chat"
        static let hideChat = "Hide chat"
        static let liveChat = "Live chat"
        static let browse = "Browse"
        static let watch = "Watch"
        static let dock = "Dock"
        static let refreshChannels = "Refresh channels"
        static let chatWidth = "chat width"
        static let resizeChat = "drag to resize chat or double-click to reset"
        static let clip = "clip last 30 s"
        static let clipping = "making the clip…"
        static let clipSaved = "clip saving to your library"
        static let clipFailed = "twitch didn't make the clip"
        static let watchingNow = "watching"
        static let openOnTwitch = "open on twitch"
        static func openOnPlatform(_ platform: String) -> String { "open on \(platform)" }
        static let playingElsewhere = "playing on the other screen"

        // MARK: delay & player mode (70.4)

        static func seconds(_ s: Double) -> String { String(format: "%.1f s", s) }
        static func delay(_ s: Double) -> String { seconds(s) }
        static func behind(_ s: Double) -> String { "\(seconds(s)) behind" }
        static let jumpToLive = "jump to live"
        static let catchingUp = "catching up…"
        static let playerMode = "player"
        static let playerLowLatency = "low latency"
        static let playerEmbed = "twitch embed"
        static let playerEmbedShort = "embed"
        static let usingEmbed = "using embed"
        static let quality = "quality"
        static let mute = "mute"
        static let unmute = "unmute"
        static let audioOnly = "audio only"
        static let audioOnlyRecommended = "audio only (recommended)"
        static let restoreVideo = "restore video"
        static let powerExtremeCap = "extreme low power · 480p cap"
        static let powerExtremeAudioOnly = "extreme low power · audio only"
        static let powerLowPowerCap = "low power · 720p30 cap"
        static let powerThermalBalancedCap = "thermal balanced · 1080p cap"
        static let loadingStream = "loading stream…"
        static let pipEnter = "picture in picture"
        static let pipExit = "exit picture in picture"
        static let inPiP = "playing in picture in picture"
        static let fullscreenEnter = "fullscreen"
        static let fullscreenExit = "exit fullscreen"
        static let showButtons = "show buttons"
        static let hideButtons = "hide buttons"
        static let fullscreenButtonsMenu = "fullscreen buttons"

        // MARK: on a tv (70.5)

        static let watchOnTV = "watch on the tv"
        static let tvTitle = "watch on the tv"
        static let close = "close"
        static let tvModeTitle = "tv mode"
        static let tvModeBadge = "best for chat"
        static let tvModeBody = "the stream fills the tv, chat stays here. about as far behind live as on the phone, so chat lines up. keep capystore open: locking the phone ends screen mirroring."
        static let tvModeSteps = ["swipe down from the top right", "tap screen mirroring", "pick your tv"]
        static let tvModeWaiting = "waiting for a tv… capystore switches by itself"
        static let tvModeUse = "put the stream on the tv"
        static let videoOnlyTitle = "video only"
        static let videoOnlyBody = "the tv plays the stream by itself, so you can lock the phone or use other apps. it runs several seconds behind, so chat waits to match."
        static let chatDelayTitle = "chat waits"
        static func chatDelay(_ s: Int) -> String { s == 0 ? "chat on time" : "chat waits \(s) s" }
        static func chatDelayChoice(_ s: Int) -> String { s == 0 ? "don't wait" : "\(s) s" }
        static let pickTV = "pick a tv"
        static let onTV = "on the tv"
        static let airPlaying = "playing on airplay"
        static let airPlay = "airplay"
        static let dim = "dim"
        static let undim = "undim"
        static let chatOnTV = "chat on tv"
        static let mirrorInstead = "mirror"
        static let tvBrand = "capystore"
        static let tvIdle = "pick a channel on the phone"
        static let toLive = "to live"
        // Apple TV multi-stream handoff ("Put on TV")
        static let putOnTV = "put on tv"
        static let appleTVTitle = "apple tv"
        static let appleTVOnlineBadge = "online"
        static let appleTVOfflineBadge = "app closed"
        static let appleTVLiveBody = "opens these streams and merged chat natively on apple tv — even if it's on wallpaper."
        static let appleTVOfflineHint = "apple tv app isn't open on wi-fi right now. queue these streams and they'll launch the moment you open capystore on apple tv."
        static let appleTVOfflineSignedOut = "open capystore on your apple tv on the same wi-fi for instant handoff, or sign in to queue streams for later."
        static let appleTVMultiNotice = "multi-stream plays natively on apple tv with merged chat. screen mirroring and airplay are single-stream only."
        static let appleTVPauseHere = "pause here"
        static func appleTVSend(count: Int) -> String {
            count <= 1 ? "put on apple tv" : "put \(count) streams on apple tv"
        }
        static func appleTVQueue(count: Int) -> String {
            count <= 1 ? "queue for apple tv" : "queue \(count) streams for apple tv"
        }
        static func appleTVSending(_ name: String) -> String { "sending to \(name)…" }
        static func appleTVSent(_ name: String, count: Int) -> String {
            let what = count <= 1 ? "stream" : "\(count) streams"
            return "playing \(what) on \(name)"
        }
        static func appleTVQueued(count: Int) -> String {
            let what = count <= 1 ? "stream" : "\(count) streams"
            return "queued \(what) · open capystore on apple tv within 10 min"
        }
        static let appleTVOfflineNoAccount = "no apple tv found on wi-fi. open capystore on apple tv or sign in to queue."

        // MARK: chat

        static let chat = "chat"
        static let connecting = "joining chat…"
        static func reconnecting(_ s: Int) -> String { "chat dropped, trying again in \(s) s" }
        static let failed = "chat can't connect"
        static let readOnlyChat = "read only"
        static let composerPrompt = "send a message"
        static let composerReadOnly = "connect twitch in the live stage to chat"
        static func composerReadOnlyPlatform(_ platform: String) -> String { "\(platform) chat is read-only" }
        static let send = "send"
        static let paused = "paused"
        static func newLines(_ n: Int) -> String { n == 1 ? "1 new message" : "\(n) new messages" }
        static let jumpDown = "back to live chat"
        static let reply = "reply"
        static let copyText = "copy message"
        static func replyingTo(_ name: String) -> String { "replying to @\(name)" }
        static let cancelReply = "cancel reply"
        static let deleted = "message deleted"
        static func slow(_ s: Int) -> String { "slow \(s) s" }
        static let emoteOnly = "emote only"
        static let subsOnly = "subs only"
        static let followersOnly = "followers only"
        static let addToSet = "add to a 7tv set…"
        static let emotes = "emotes"
        static let emoteFilter = "find an emote"
        static let emotesLoading = "loading this channel's emotes…"
        static let emotesNone = "no emote by that name"
        static let showEmotes = "emotes"
        static let hideEmotes = "hide emotes"
        static let hideKeyboard = "hide keyboard"
        static let emotesChannel = "this channel · 7tv"
        static let emotesYours = "your twitch emotes"
        static let emotesGlobal = "7tv global"
        // the picker's sections and tiles (70.6)
        static func emotesChannelSevenTv(_ channel: String) -> String { "\(channel) · 7tv" }
        static func emotesChannelTwitch(_ channel: String) -> String { "\(channel) · twitch" }
        static let emotesTwitchGlobal = "twitch global"
        static let emotesRecent = "recent"
        static let emotesEmpty = "no emotes here yet"
        static let copyName = "copy name"
        static let locked = "subscribe to use"

        // MARK: in the pane

        static let pause = "pause"
        static let play = "play"
        static let stop = "stop watching"
        static func watching(_ n: Int) -> String { "\(viewers(n)) watching" }

        // MARK: dual stream

        static let watchAlongside = "watch alongside"
        static let addSecondStream = "add 2nd stream"
        static let addSecondShort = "2nd"
        static let clipShort = "clip"
        static let swapShort = "swap"
        static let swapSecondStream = "switch 2nd stream"
        static let pickSecondStreamTitle = "add 2nd stream"
        static let pickSecondStreamPrompt = "twitch, kick, or youtube live link"
        static let pickSecondStreamEmpty = "pick a live channel or paste a twitch, kick, or youtube link"
        static let dualFocusInset = "focus"
        static let dualSplit5050 = "50/50"
        static let dualSideBySide32x9 = "32:9 side by side"
        static let dualFocus16x9 = "16:9 focus + inset"
        static let swapFocus = "swap focus"
        static let tapToFocus = "tap to focus"
        static let audioMix = "mix"
        static let audioPinned = "pinned"
        static let audioFollowsFocus = "follows focus"
        static let audioUnpin = "follow focus"
        static let audioMixerLabel = "audio balance"
        static func keepOnly(_ name: String) -> String { "keep only \(name)" }
        static func dropStream(_ name: String) -> String { "drop \(name)" }
        static let dropSecondary = "drop 2nd stream"
        static let dualAirPlayUnavailable = "airplay pauses in dual stream"
        static let dualPiP = "dual picture in picture"
        static let floatingWindow = "floating window"
        static let closeFloatingWindow = "return to window"
        static let suspendedOnLock = "paused while locked"
        static let thermalSteppedDown = "reduced quality (thermal)"

        // MARK: multi stream (3-4 streams)

        static let addStream = "add stream"
        static func addStreamTitle(current: Int, max: Int) -> String { "add stream (\(current)/\(max))" }
        static func streamsCount(_ count: Int, max: Int) -> String { "\(count)/\(max)" }
        static let maxStreamsReached = "4 streams max"
        static let spotlightLayout = "spotlight"
        static let gridLayout = "grid"
        static let quadGrid = "2×2 grid"
        static let mosaicLayout = "2+1 mosaic"
        static let foldSafeLayout = "1 + 2 split"
        static let multiAudio = "audio"
        static let audioMixerTitle = "stream audio"
        static let mixAll = "mix all"
        static func mixActiveCount(_ count: Int) -> String { "mix \(count)" }
        static let solo = "solo"
        static let streamsMenu = "streams"
        static let qualityAutoBudget = "auto quality budget"
        static let qualityResetAuto = "reset auto quality"
        static let spotlightPiP = "spotlight pip"
        static let multiAirPlayUnavailable = "airplay pauses in multi-stream"
        static func replaceStream(_ name: String) -> String { "replace \(name)" }
        static func plusMore(_ count: Int) -> String { "+\(count)" }

        // MARK: clip, record & split-frame studio

        static let clipTwitchServer = "clip on twitch"
        static func clipLast(_ seconds: Int) -> String { "clip last \(seconds) s" }
        static func durationChoice(_ seconds: Int) -> String { "\(seconds)s" }
        static let record = "record"
        static let recordPlusChat = "record (+ chat)"
        static let stopRecording = "stop rec"
        static let recordingPill = "rec"
        static let savingDraft = "saving draft…"
        static let drafts = "drafts"
        static let draftsTitle = "stream drafts"
        static let draftsEmptyTitle = "no stream drafts yet"
        static let draftsEmptyBody = "tap clip to save the last 30 s or 60 s from the rolling buffer, or record to capture a longer segment with synced chat."
        static let draftKindClip = "clip"
        static let draftKindRecording = "recording"
        static let editNow = "edit now"
        static let openInEditor = "edit split-frame"
        static let sendToStudio = "send to studio"
        static let sendToStudioSub = "no render · opens live layers"
        static let sendingToStudio = "sending to studio…"
        static let sentToStudio = "opened in studio"
        static let renderVideo = "render"
        static let renderingVideo = "rendering…"
        static let savedPrivate = "saved to library (private)"
        static let draftNewBadge = "new"
        static let chatIncluded = "+ chat"
        static func chatLines(_ count: Int) -> String { count == 1 ? "1 chat line" : "\(count) chat lines" }
        static func buffered(_ current: Int, _ max: Int) -> String { "\(current) / \(max) s buffered" }
        static func partialBufferNote(_ actual: Int, requested: Int) -> String {
            "only \(actual) s was buffered (requested \(requested) s)"
        }
        static func savedDraftToast(_ seconds: Int, chatCount: Int) -> String {
            chatCount > 0 ? "saved \(seconds) s + \(chatCount) chat" : "saved \(seconds) s draft"
        }
        static func chatDroppedWarning(_ seconds: Int) -> String {
            "chat dropped for \(seconds) s (reconnect). the video is whole."
        }
        static let embedBufferNote = "switch to low latency to clip or record on device"
        static let waitingForBuffer = "buffering stream…"
        static let regionA = "A"
        static let regionB = "B"
        static let regionALabel = "region A · facecam"
        static let regionBLabel = "region B · gameplay"
        static let layoutSplit5050 = "50/50"
        static let orientationPortrait = "9:16 portrait"
        static let orientationLandscape = "16:9 landscape"
        static let layoutSplit4060 = "40/60"
        static let layoutSplit3565 = "35/65"
        static let layoutPiP = "pip"
        static let layoutSingle = "single"
        static let layoutFullFrame = "full 16:9"
        static let removeSplit = "remove split"
        static let swapRegions = "swap A ⇅ B"
        static let sourcePickerHint = "drag A & B on the 16:9 frame · corners resize aspect-locked"
        static let seamHint = "drag seam (snaps to 35 / 40 / 50 / 60 / 65)"
        static let chatLayer = "chat overlay"
        static let chatPlacementBottom = "bottom"
        static let chatPlacementSeam = "seam"
        static let chatPlacementTop = "top"
        static let chatPlacementBand = "band"
        static let chatPlacementRightOverlay = "right"
        static let chatPlacementSidebar = "sidebar"
        static let chatLookGlass = "liquid glass"
        static let chatLookClear = "clear text"
        static let chatSize = "size"
        static let chatEmotes = "7tv emotes"
        static let chatBadges = "badges"
        static let chatPaints = "paints"
        static let chatSyncNudge = "sync nudge"
        static let chatDroppedHere = "chat dropped · reconnecting"
        static let laneChat = "chat"
        static let renameDraft = "rename draft…"
        static let renameDraftTitle = "rename draft"
        static let deleteDraft = "delete draft"
        static let studioTag = "stream draft"

        // MARK: favourites & offline 7tv emotes

        static let favourites = "favourites"
        static let favourite = "favourite & cache 7tv"
        static let favouriteShort = "favourite"
        static let unfavourite = "remove favourite"
        static let favourited = "favourited"
        static let syncEmotes = "sync 7tv emotes"
        static let syncAllEmotes = "sync"
        static let syncingEmotes = "syncing 7tv…"
        static func syncingProgress(_ cached: Int, _ total: Int) -> String {
            total > 0 ? "caching \(cached)/\(total) emotes…" : syncingEmotes
        }
        static func cachedEmotes(_ count: Int, animated: Int) -> String {
            guard count > 0 else { return noSevenTvSet }
            if count == 1 { return "1 7tv emote · offline" }
            if animated > 0 { return "\(count) 7tv emotes (\(animated) animated) · offline" }
            return "\(count) 7tv emotes · offline"
        }
        static func cachedEmotesCompact(_ count: Int) -> String {
            count == 1 ? "1 7tv emote" : "\(count) 7tv emotes"
        }
        static let noSevenTvSet = "no 7tv set"
        static let waitingToSync = "waiting to sync 7tv"
        static func offlineCacheSummary(bytes: Int64) -> String {
            "\(Copy.Storage.size(bytes)) offline"
        }

        // MARK: emote inspector

        static let emoteInsert = "insert in chat"
        static let emoteCopyName = "copy name"
        static let emoteCopied = "copied"
        static let emoteOpenSevenTv = "open on 7tv"
        static let emoteAnimated = "animated"
        static let emoteZeroWidth = "zero-width"
        static let emoteStackLabel = "stacked emotes"
        static func emoteSource(_ source: ChatEmote.Source) -> String {
            switch source {
            case .twitch: "twitch"
            case .sevenTv: "7tv channel"
            case .sevenTvGlobal: "7tv global"
            case .kick: "kick"
            case .youtube: "youtube"
            }
        }

        // MARK: power & emote pause feedback

        static let emotesPausedReduceMotion = "emotes paused · reduce motion"
        static func emotesPaused(_ reason: PowerReason) -> String {
            "emotes paused · \(reason.shortLabel)"
        }
        static let powerOverridePill = "full power"
        static let powerOverrideButton = "override · keep emotes & quality"
        static let powerReturnAuto = "return to auto power"
        static let powerModeMenu = "power mode"
        static let reduceMotionReason = "animated emotes are paused because reduce motion is turned on in system accessibility settings."
        static func powerPausedReason(_ reason: PowerReason, tier: PowerTier) -> String {
            let tierName = tier.label.lowercased()
            switch reason {
            case .lowPowerMode:
                return "animated emotes are paused because ios low power mode is on (\(tierName))."
            case .thermalFair, .thermalSerious:
                return "animated emotes are paused because your device is warm (\(tierName))."
            case .thermalCritical:
                return "animated emotes are paused because your device is hot (\(tierName))."
            case .memoryPressure:
                return "animated emotes are paused temporarily due to memory pressure (\(tierName))."
            case .userPreference:
                return "animated emotes are paused by your power mode setting (\(tierName))."
            case .normal:
                return "animated emotes are paused (\(tierName))."
            }
        }
        static let powerOverrideDetail = "ignoring battery and thermal limits so emotes and stream quality stay uncapped."
    }

    /// Lowercase copy for Twitch VOD watching, synchronized 7TV chat replay, and Watch-First VOD clipping.
    enum TwitchVOD {
        static let vodBadge = "vod"
        static let watchVOD = "watch vod"
        static func watchVODFrom(_ clock: String) -> String { "watch vod · \(clock)" }
        static let saveToLibrary = "save to library"
        static let vodChooserSubtitle = "watch with 7tv chat replay or save to your library"
        static func vodChooserSubtitleAt(_ clock: String) -> String { "starts at \(clock) · watch with 7tv chat or save" }
        static let continueWatching = "continue watching"
        static let removeContinue = "remove from continue watching"
        static func resumeAt(_ clock: String) -> String { "resume · \(clock)" }
        static let pastBroadcasts = "past broadcasts"
        static let highlights = "highlights"
        static let uploads = "uploads"
        static let browseVODs = "past broadcasts"
        static func channelVODsTitle(_ channel: String) -> String { "\(channel) · vods" }
        static let noVODs = "no videos found"
        static let loadingVOD = "loading vod…"
        static let loadingVODs = "loading videos…"
        static let audioMuted = "audio muted"
        static let includesMutedAudio = "includes muted audio"
        static let includesMutedSentence = "this clip includes muted audio."
        static let rangeDragHint = "drag either edge or adjust by one second."
        static let mutedAudioMenu = "muted audio"
        static let chatReplay = "chat replay"
        static let sevenTvBadge = "7tv"
        static let synced = "synced"
        static let jumpToPlayhead = "jump to playhead"
        static let noChatReplay = "no chat replay for this vod"
        static let noChatReplayTitle = "no chat replay"
        static let noChatReplayBody = "chat replay wasn't saved for this broadcast."
        static let chatFailedTitle = "chat couldn't load"
        static let chatFailedBody = "you can still watch and clip this broadcast."
        static let chatUnavailableTitle = "chat replay unavailable"
        static let chatUnavailableBody = "chat will reopen with the video if a replay was saved."
        static let replayUnavailableTitle = "replay unavailable"
        static let replayUnavailableBody = "this broadcast couldn't load. try again or choose another video."
        static let tryAgain = "try again"
        static let viewDrafts = "view drafts"
        static let playbackSettings = "playback"
        static let setClipRange = "set clip range"
        static let chatPeaksAndMuted = "chat peaks & muted audio"
        static let previousPeak = "previous peak"
        static let nextPeak = "next peak"
        static func peaksCount(_ count: Int) -> String { count == 1 ? "1 peak" : "\(count) peaks" }
        static let reviewedLegend = "reviewed"
        static let sampledLegend = "sampled"
        static let mutedLegend = "muted audio"
        static let currentCosmeticsNote = "emotes, badges, and paints reflect current 7tv settings."
        static let clip30s = "clip 30s"
        static let range = "range"
        static let clipRange = "clip range"
        static let trimClip = "trim clip"
        static let playSelection = "play selection"
        static let previewSound = "play selection with sound"
        static let stopSelection = "stop preview"
        static let clipMuted = "twitch muted part of this selection"
        static let clipFullyMuted = "twitch muted this entire selection"
        static let editSelection = "edit clip"
        static let cancelRecording = "discard recording"
        static let finishRecording = "stop and edit clip"
        static let stopClip = "stop"
        static func trimClock(_ seconds: Double) -> String {
            let tenths = Int((max(0, seconds) * 10).rounded())
            let time = TwitchVODAddress.formatClock(Double(tenths / 10))
            return "\(time).\(tenths % 10)"
        }
        static let markIn = "in"
        static let markOut = "out"
        static let preview = "preview"
        static let stopPreview = "stop loop"
        static func editClip(_ seconds: Int) -> String { "edit clip (\(seconds)s)" }
        static let adjustRange = "adjust range"
        static let chatPeaks = "chat peaks"
        static let hypeLegend = "solid bars show replayed chat · dotted bars show samples · coral marks muted audio."
        static let draftKindVODClip = "vod clip"
        static let saveToPhotos = "save to photos"
        static let shareClip = "share mp4…"
        static let saveToFiles = "save to files…"
        static let exportingLocal = "rendering clip…"
        static let savedToPhotos = "saved to photos"
        static let expandChat = "expand chat"
        static let showControls = "show controls"
        static let speed = "speed"
        static let skipBack10 = "back 10s"
        static let skipForward10 = "forward 10s"
        static func broadcastType(_ type: TwitchVODBroadcastType) -> String {
            switch type {
            case .archive: return pastBroadcasts
            case .highlight: return highlights
            case .upload: return uploads
            }
        }
        static func speedLabel(_ rate: Double) -> String {
            if abs(rate - 1.0) < 0.01 { return "1×" }
            if abs(rate - 2.0) < 0.01 { return "2×" }
            if abs(rate - 0.5) < 0.01 { return "0.5×" }
            if abs(rate - 1.5) < 0.01 { return "1.5×" }
            return String(format: "%.2g×", rate)
        }
    }
}
