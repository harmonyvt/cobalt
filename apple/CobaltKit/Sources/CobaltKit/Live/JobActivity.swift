import Foundation
#if os(iOS) && canImport(ActivityKit)
import ActivityKit
#endif

// The app's side of the job island (apple/CONTRACT-JOBLIVE.md 5). The three managers (`LiveActivityManager` for saves,
// uploads and makes, `EditLiveManager` for editor renders, `ChatLiveManager` for chat replies) all show one ActivityKit
// type, `CobaltJobActivityAttributes` with `JobLiveState`. This file holds what they share: the seam over one activity
// (`JobActivityHandle`), the timings, the deep links and the one ActivityKit adapter behind all three managers.

// MARK: - the seam

/// One job activity, as the managers see it. The real one wraps `Activity<CobaltJobActivityAttributes>` (iOS only); tests
/// and the Mac use fakes, so the managers' logic runs under `swift test` on macOS.
@MainActor
protocol JobActivityHandle: AnyObject, Sendable {
    /// The system's id of this activity: two handles with the same `attributes.id` but different ids are two activities
    /// (a duplicate).
    var activityID: String { get }
    /// Fixed for the activity's life. `id` is the run, render or thread it shows.
    var attributes: JobLiveAttributes { get }
    /// What it shows now.
    var state: JobLiveState { get }
    /// Ended or dismissed: nothing can be written to it any more.
    var isEnded: Bool { get }
    /// Its stale date lies ahead: someone is writing it.
    func isFresh(at now: Date) -> Bool
    /// The activity's update push token, lowercase hex: the current value first, then every change.
    func pushTokens() -> AsyncStream<String>
    func update(_ state: JobLiveState, staleDate: Date?) async
    /// `state` nil: it ends showing what it shows now. `dismissAt` nil: `.immediate`.
    func end(_ state: JobLiveState?, dismissAt: Date?) async
}

// MARK: - timings and links

/// How long a job activity stays fresh and how long a finished one stays on the Lock Screen (APP-API-CONTRACT 8.12, 8.13).
enum JobLiveTimes {
    /// An app-written state goes stale this long after it was written (the server's JOB_STALE_S): the widget then says
    /// "still working, no news for 3 min".
    static let staleSeconds: Double = 180
    /// A finished job: 60 s, 120 s when it has a link to copy.
    static let doneSeconds: Double = 60
    static let doneWithLinkSeconds: Double = 120
    /// A failed or lost job.
    static let failedSeconds: Double = 300

    /// The dismissal of an ended save, upload, make or busy period, from what it ends with.
    static func dismissal(of state: JobLiveState) -> Double {
        switch state.phase {
        case .done: return state.link != nil ? doneWithLinkSeconds : doneSeconds
        default: return failedSeconds         // failed and lost (an end is never working or waiting)
        }
    }

    /// The dismissal of an ended busy period, from its jobs' rows: a failed or lost job keeps it 300 s, so the failure is
    /// seen; otherwise 60 s, or 120 s when a job has a link to copy.
    static func dismissal(ofPeriod jobs: [JobLiveJob]) -> Double {
        if jobs.contains(where: { $0.state.phase == .failed || $0.state.phase == .lost }) { return failedSeconds }
        return jobs.contains { $0.state.link != nil } ? doneWithLinkSeconds : doneSeconds
    }
}

/// Where a tap on a job activity goes (`JobLiveAttributes.open`). Nil lets the widget open capystore itself; the server
/// never sets one, so the widget handles nil anyway.
enum JobLiveLinks {
    /// The tray of jobs: the busy period's activity and editor renders.
    static let jobs = "cobalt-apple://jobs"

    /// A share-sheet run the app took over opens that run (`cobalt-apple://job/<run>`, CONTRACT-SHARE-QUICK.md section 4);
    /// the app's own runs just open capystore.
    static func run(_ a: LiveRunAttributes) -> String? {
        a.origin == "share" ? "cobalt-apple://job/\(a.run)" : nil
    }
}

/// The kinds each manager follows (`JobLiveAttributes.kind`). Every job activity arrives through the same ActivityKit type,
/// so each manager picks its own.
enum JobLiveKinds {
    /// A swarm (push-started by the server, run id `swarm:<id>`, APP-API-CONTRACT 61.5) is followed like an agent's save: the
    /// manager adopts the activity and hands its update token to the server.
    static let saves: Set<String> = ["save", "upload", "make", "many", SwarmLiveActivities.kind]
    static let edits: Set<String> = ["edit"]
    static let chats: Set<String> = ["chat"]
    static let audio: Set<String> = [AudioLevelLiveManager.kind]
    static let clipRender: Set<String> = [ClipRenderLiveManager.kind]
}

// MARK: - ActivityKit

#if os(iOS) && canImport(ActivityKit)

@MainActor
final class ActivityKitJobHandle: JobActivityHandle {
    /// ActivityKit's `Activity` is not `Sendable`; every use here is on the main actor.
    nonisolated(unsafe) let activity: Activity<CobaltJobActivityAttributes>

    init(_ activity: Activity<CobaltJobActivityAttributes>) { self.activity = activity }

    var activityID: String { activity.id }
    var attributes: JobLiveAttributes { activity.attributes.job }
    var state: JobLiveState { activity.content.state }

    var isEnded: Bool {
        switch activity.activityState {
        case .ended, .dismissed: return true
        default: return false
        }
    }

    func isFresh(at now: Date) -> Bool {
        guard let stale = activity.content.staleDate else { return false }
        return stale > now
    }

    func pushTokens() -> AsyncStream<String> {
        let activity = activity
        return AsyncStream { continuation in
            let task = Task {
                for await data in activity.pushTokenUpdates { continuation.yield(data.liveHex) }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func update(_ state: JobLiveState, staleDate: Date?) async {
        await activity.update(ActivityContent(state: state, staleDate: staleDate))
    }

    func end(_ state: JobLiveState?, dismissAt: Date?) async {
        let content = state.map { ActivityContent(state: $0, staleDate: nil) }
        await activity.end(content, dismissalPolicy: dismissAt.map { .after($0) } ?? .immediate)
    }
}

/// The real adapter behind all managers: `Activity<CobaltJobActivityAttributes>`, narrowed to the manager's kinds.
@MainActor
final class ActivityKitJobAdapter: LiveActivityAdapter, EditLiveAdapter, ChatLiveAdapter, AudioLevelLiveAdapter, ClipRenderLiveAdapter {
    private let kinds: Set<String>

    private init(kinds: Set<String>) { self.kinds = kinds }

    /// Saves, uploads, makes and the busy period (`LiveActivityManager`).
    static func saves() -> ActivityKitJobAdapter { ActivityKitJobAdapter(kinds: JobLiveKinds.saves) }

    /// Editor renders (`EditLiveManager`).
    static func edits() -> ActivityKitJobAdapter { ActivityKitJobAdapter(kinds: JobLiveKinds.edits) }

    /// Chat replies (`ChatLiveManager`).
    static func chats() -> ActivityKitJobAdapter { ActivityKitJobAdapter(kinds: JobLiveKinds.chats) }

    /// Audio loudness leveling (`AudioLevelLiveManager`).
    static func audio() -> ActivityKitJobAdapter { ActivityKitJobAdapter(kinds: JobLiveKinds.audio) }

    /// On-device Twitch clip renders (`ClipRenderLiveManager`).
    static func clipRender() -> ActivityKitJobAdapter { ActivityKitJobAdapter(kinds: JobLiveKinds.clipRender) }

    /// Live Activities are allowed for capystore (Settings > capystore > Live Activities).
    static var activitiesAllowed: Bool { ActivityAuthorizationInfo().areActivitiesEnabled }

    var isAvailable: Bool { Self.activitiesAllowed }

    var activities: [any JobActivityHandle] {
        Activity<CobaltJobActivityAttributes>.activities
            .filter { kinds.contains($0.attributes.kind) }
            .map { ActivityKitJobHandle($0) }
    }

    func request(_ job: JobLiveJob, staleDate: Date, push: Bool) throws -> any JobActivityHandle {
        let activity = try Activity.request(
            attributes: CobaltJobActivityAttributes(job.attributes),
            content: ActivityContent(state: job.state, staleDate: staleDate),
            pushType: push ? .token : nil)
        return ActivityKitJobHandle(activity)
    }

    /// The job type's push-to-start token, lowercase hex: one token starts every kind (APP-API-CONTRACT 8.13).
    func startTokens() -> AsyncStream<String> {
        AsyncStream { continuation in
            let task = Task {
                for await data in Activity<CobaltJobActivityAttributes>.pushToStartTokenUpdates {
                    continuation.yield(data.liveHex)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    var currentStartToken: String? { Activity<CobaltJobActivityAttributes>.pushToStartToken?.liveHex }

    /// Job activities the system created (a push-to-start), of this manager's kinds.
    func newActivities() -> AsyncStream<any JobActivityHandle> {
        let kinds = kinds
        return AsyncStream { continuation in
            let task = Task {
                for await activity in Activity<CobaltJobActivityAttributes>.activityUpdates
                where kinds.contains(activity.attributes.kind) {
                    let handle: any JobActivityHandle = ActivityKitJobHandle(activity)
                    continuation.yield(handle)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
#endif
