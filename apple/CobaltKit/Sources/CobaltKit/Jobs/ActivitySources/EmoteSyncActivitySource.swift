import Foundation

/// Offline 7TV emote set syncs (`TwitchStore.offlineEmotes.syncJobs`).
///
/// Tier `.download` so active emote syncs drive the Activity Pill progress ring and appear in the Activity
/// sheet right alongside on-device downloads, with cancel / retry / dismiss routed back to `OfflineEmoteSetEngine`.
@MainActor
final class EmoteSyncActivitySource: ActivitySource {
    let tier = ActivityTier.download

    private let unified: UnifiedQueue

    init(unified: UnifiedQueue) {
        self.unified = unified
    }

    func statuses(now: Date) -> [JobStatus] {
        let jobs = unified.emoteSyncJobs?() ?? []
        guard !jobs.isEmpty else { return [] }
        return jobs.compactMap { job in
            if !job.isActive, now.timeIntervalSince(job.lastMoment) >= UnifiedQueue.finishedLinger {
                return nil
            }
            return JobStatus(emoteSync: job, now: now)
        }
    }

    func perform(_ action: ActivityModel.Action, on status: JobStatus) async -> Bool {
        guard case .emoteSync(let channel) = status.ref else { return false }
        switch action {
        case .cancel:
            unified.cancelEmoteSync?(channel)
        case .retry:
            unified.retryEmoteSync?(channel)
        case .dismiss:
            unified.dismissEmoteSync?(channel)
        case .focus:
            break
        }
        return true
    }
}
