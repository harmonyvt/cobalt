import Foundation

// Live Activity for on-device Twitch clip renders (`TwitchClipDraftStore.renderJobs`): shows one clean
// Dynamic Island / Lock Screen card while one or more clips render and upload to the Private Library,
// using the shared `CobaltJobActivityAttributes` / `JobLiveState` widget (`kind: "clip-render"`).
// Multiple queued clips stay grouped in one activity rather than flooding ActivityKit.

/// The part of ActivityKit `ClipRenderLiveManager` uses (`ActivityKitJobAdapter.clipRender()` on iOS; fakes in macOS tests).
@MainActor
protocol ClipRenderLiveAdapter: AnyObject {
    var isAvailable: Bool { get }
    var activities: [any JobActivityHandle] { get }
    func request(_ job: JobLiveJob, staleDate: Date, push: Bool) throws -> any JobActivityHandle
}

@MainActor
final class ClipRenderLiveManager {
    nonisolated static let activityID = "clip-render"
    nonisolated static let kind = "clip-render"
    nonisolated static let staleAfter: TimeInterval = JobLiveTimes.staleSeconds
    /// Minimum progress jump before sending a pure-progress ActivityKit update within the same step.
    nonisolated static let progressStepThreshold: Double = 0.05
    /// Time ceiling between pure-progress updates so slower encodes still tick visibly.
    nonisolated static let minUpdateInterval: TimeInterval = 1.0

    private let adapter: any ClipRenderLiveAdapter
    private let now: () -> Date
    private var handle: (any JobActivityHandle)?
    private var lastState: JobLiveState?
    private var lastUpdateAt: Date?
    private var batchStart: Date?
    private var batchJobIDs: Set<String> = []
    private var lastKnown: [String: TwitchClipRenderJob] = [:]

    private var pendingJobs: [TwitchClipRenderJob]?
    private var drainTask: Task<Void, Never>?

    init(adapter: any ClipRenderLiveAdapter, now: @escaping () -> Date) {
        self.adapter = adapter
        self.now = now
    }

    /// Coalesces rapid `renderJobs` mutations into a single serialized observation loop so ActivityKit
    /// updates never race or overwrite a newer state with an older one.
    func schedule(_ jobs: [TwitchClipRenderJob]) {
        pendingJobs = jobs
        guard drainTask == nil else { return }
        drainTask = Task { @MainActor [weak self] in
            guard let self else { return }
            while let next = self.pendingJobs {
                self.pendingJobs = nil
                await self.observe(next)
                if Task.isCancelled { break }
            }
            self.drainTask = nil
        }
    }

    /// Tests: waits for any coalesced `schedule(_:)` updates to finish applying.
    func waitForScheduled() async {
        while let task = drainTask {
            await task.value
        }
    }

    /// Reconciles the Live Activity with the latest snapshot of `TwitchClipDraftStore.renderJobs`.
    func observe(_ jobs: [TwitchClipRenderJob]) async {
        for job in jobs {
            lastKnown[job.id] = job
        }

        let active = jobs.filter(\.isActive)
        if !active.isEmpty {
            if batchStart == nil {
                batchStart = active.map(\.createdAt).min() ?? now()
            }
            for job in active {
                batchJobIDs.insert(job.id)
            }
            let currentNow = now()
            let state = buildActiveState(active: active)
            if let h = currentHandle() {
                if shouldPushUpdate(state, at: currentNow) {
                    lastState = state
                    lastUpdateAt = currentNow
                    await h.update(state, staleDate: currentNow.addingTimeInterval(Self.staleAfter))
                }
            } else if adapter.isAvailable {
                let attrs = JobLiveAttributes(
                    id: Self.activityID,
                    kind: Self.kind,
                    title: "clip render",
                    agent: false,
                    open: JobLiveLinks.jobs
                )
                if let h = try? adapter.request(
                    JobLiveJob(attributes: attrs, state: state),
                    staleDate: currentNow.addingTimeInterval(Self.staleAfter),
                    push: false
                ) {
                    handle = h
                    lastState = state
                    lastUpdateAt = currentNow
                }
            }
            return
        }

        // No clip renders are active anymore: end any open Live Activity cleanly.
        guard let h = currentHandle() else {
            resetBatch()
            return
        }
        if let final = buildFinalState() {
            let dismissAfter = final.phase == .done && final.detail == nil
                ? JobLiveTimes.doneSeconds
                : JobLiveTimes.failedSeconds
            await h.end(final, dismissAt: now().addingTimeInterval(dismissAfter))
        } else {
            // Every active job in the batch was cancelled before settling: dismiss immediately.
            await h.end(nil, dismissAt: nil)
        }
        resetBatch()
    }

    /// Ends any lingering clip render activity immediately.
    func stopAll() async {
        pendingJobs = nil
        drainTask?.cancel()
        drainTask = nil
        for h in adapter.activities where !h.isEnded {
            await h.end(nil, dismissAt: nil)
        }
        if let h = handle, !h.isEnded {
            await h.end(nil, dismissAt: nil)
        }
        resetBatch()
    }

    private func currentHandle() -> (any JobActivityHandle)? {
        if let h = handle, !h.isEnded { return h }
        if let h = adapter.activities.first(where: { $0.attributes.id == Self.activityID && !$0.isEnded }) {
            handle = h
            return h
        }
        handle = nil
        return nil
    }

    private func resetBatch() {
        handle = nil
        lastState = nil
        lastUpdateAt = nil
        batchStart = nil
        batchJobIDs.removeAll()
        lastKnown.removeAll()
    }

    private func shouldPushUpdate(_ state: JobLiveState, at currentNow: Date) -> Bool {
        guard let previous = lastState else { return true }
        if state == previous { return false }
        // Structural transitions (phase, step, headline, detail, or determinate <-> indeterminate) push immediately.
        if state.phase != previous.phase
            || state.step != previous.step
            || state.headline != previous.headline
            || state.detail != previous.detail
            || state.result != previous.result {
            return true
        }
        switch (previous.fraction, state.fraction) {
        case (nil, .some), (.some, nil):
            return true
        case (.some(let old), .some(let new)):
            if abs(new - old) >= Self.progressStepThreshold { return true }
            if let lastUpdateAt, currentNow.timeIntervalSince(lastUpdateAt) >= Self.minUpdateInterval {
                return true
            }
            return false
        case (nil, nil):
            return state.compact != previous.compact
        }
    }

    private func buildActiveState(active: [TwitchClipRenderJob]) -> JobLiveState {
        let total = max(batchJobIDs.count, active.count)
        let settledDone = batchJobIDs.filter { lastKnown[$0]?.isDone == true }.count
        let settledFailed = batchJobIDs.filter { lastKnown[$0]?.isFailed == true }.count
        let settled = min(total, settledDone + settledFailed)
        let since = floor((batchStart ?? now()).timeIntervalSince1970)
        let steps = ["render", "upload"]

        if total <= 1, let single = active.first {
            let aspect = Self.aspectLabel(single.orientation)
            switch single.state {
            case .queued:
                return JobLiveState(
                    phase: .waiting,
                    steps: steps,
                    step: 0,
                    headline: "waiting to render",
                    detail: "\(single.channel) · \(aspect)",
                    fraction: nil,
                    compact: "…",
                    since: since
                ).canonical()
            case .rendering:
                let frac = Self.roundedFraction(single.fraction ?? 0.01)
                let pct = Int((frac * 100).rounded())
                return JobLiveState(
                    phase: .working,
                    steps: steps,
                    step: 0,
                    headline: "rendering \(single.title)",
                    detail: "\(single.channel) · \(aspect)",
                    fraction: frac,
                    compact: "\(pct)%",
                    since: since
                ).canonical()
            case .uploading:
                let frac = Self.roundedFraction(single.fraction ?? 0.85)
                let pct = Int((frac * 100).rounded())
                return JobLiveState(
                    phase: .working,
                    steps: steps,
                    step: 1,
                    headline: "uploading \(single.title)",
                    detail: "saving to library (private)",
                    fraction: frac,
                    compact: "\(pct)%",
                    since: since
                ).canonical()
            case .done, .failed:
                break
            }
        }

        let current = active.first(where: { !$0.isWaiting }) ?? active.first
        let isUploading: Bool
        if let current, case .uploading = current.state {
            isUploading = true
        } else {
            isUploading = false
        }
        let currentFraction = current?.fraction ?? 0
        let combined = Self.roundedFraction(
            total > 0 ? min(1, max(0, (Double(settled) + currentFraction) / Double(total))) : 0
        )
        let verb = isUploading ? "uploading" : "rendering"
        let headline = "\(verb) clips · \(settled) of \(total)"
        let detail = current?.title
        let compact = "\(settled)/\(total)"

        return JobLiveState(
            phase: .working,
            steps: steps,
            step: isUploading ? 1 : 0,
            headline: headline,
            detail: detail,
            fraction: combined,
            compact: compact,
            since: since
        ).canonical()
    }

    /// Returns `nil` when every job in the batch was cancelled before finishing or failing.
    private func buildFinalState() -> JobLiveState? {
        let since = floor((batchStart ?? now()).timeIntervalSince1970)
        let steps = ["render", "upload"]
        let items = batchJobIDs.compactMap { lastKnown[$0] }
        let done = items.filter(\.isDone)
        let failed = items.filter(\.isFailed)
        let doneCount = done.count
        let failedCount = failed.count

        if doneCount == 0 && failedCount == 0 {
            return nil
        }

        if doneCount > 0 && failedCount == 0 {
            let headline = doneCount == 1 ? "clip saved to library" : "\(doneCount) clips saved"
            let result: String
            if doneCount == 1, let first = done.first {
                result = "\(first.channel) · \(Self.aspectLabel(first.orientation)) · private"
            } else {
                result = "\(doneCount) private clips"
            }
            return JobLiveState(
                phase: .done,
                steps: steps,
                step: 2,
                headline: headline,
                fraction: 1,
                compact: "✓",
                since: since,
                result: result
            ).canonical()
        }

        if doneCount > 0 && failedCount > 0 {
            return JobLiveState(
                phase: .done,
                steps: steps,
                step: 2,
                headline: "\(doneCount) saved · \(failedCount) failed",
                detail: "open queue to retry",
                fraction: 1,
                compact: "\(doneCount)/\(doneCount + failedCount)",
                since: since,
                result: "\(doneCount) ready · \(failedCount) failed"
            ).canonical()
        }

        return JobLiveState(
            phase: .failed,
            steps: steps,
            step: 0,
            headline: failedCount <= 1 ? "clip render failed" : "\(failedCount) clips failed",
            detail: failed.first?.errorMessage ?? "try again from the queue",
            compact: "!",
            since: since
        ).canonical()
    }

    private static func aspectLabel(_ orientation: TwitchClipOrientation) -> String {
        orientation == .landscape ? "16:9" : "9:16"
    }

    private static func roundedFraction(_ value: Double) -> Double {
        let clamped = min(1, max(0, value))
        return (clamped * 100).rounded() / 100
    }
}
