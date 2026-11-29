import Foundation

/// On-device Twitch clip renders (`TwitchClipDraftStore.renderJobs`).
///
/// Tier `.pipeline` so local clip renders appear at the top of `ActivitySummary.running`, drive the
/// Activity Pill progress ring while the owner keeps watching, and work regardless of server queue polling.
@MainActor
final class ClipRenderActivitySource: ActivitySource {
    let tier = ActivityTier.pipeline

    private let unified: UnifiedQueue

    init(unified: UnifiedQueue) {
        self.unified = unified
    }

    func statuses(now: Date) -> [JobStatus] {
        let jobs = unified.clipRenders?() ?? []
        guard !jobs.isEmpty else { return [] }
        let hasRunning = jobs.contains { job in
            switch job.state {
            case .rendering, .uploading: return true
            case .queued, .done, .failed: return false
            }
        }
        var out: [JobStatus] = []
        var waitingIndex = 0
        for job in jobs {
            if !job.isActive, now.timeIntervalSince(job.lastMoment) >= UnifiedQueue.finishedLinger {
                continue
            }
            let ahead: Int?
            if job.isWaiting {
                ahead = (hasRunning ? 1 : 0) + waitingIndex
                waitingIndex += 1
            } else {
                ahead = nil
            }
            out.append(JobStatus(clipRender: job, queueAhead: ahead, now: now))
        }
        return out
    }

    func perform(_ action: ActivityModel.Action, on status: JobStatus) async -> Bool {
        guard case .clipRender(let id) = status.ref else { return false }
        switch action {
        case .cancel:
            unified.cancelClipRender?(id)
        case .retry:
            unified.retryClipRender?(id)
        case .dismiss:
            unified.dismissClipRender?(id)
        case .focus:
            break
        }
        return true
    }
}
