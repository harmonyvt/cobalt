import CobaltKit
import SwiftUI

/// Compact Runtime Inspector panel / popover showing VM RAM vs the 1.5 GB Jetsam line,
/// active local LLM status, WebKit Wasm JIT stats, installed `.erofs` images (with inline R2 setup),
/// guest services, and boot / confirmed restart / smoke actions.
struct TerminalRuntimePopover: View {
    let model: AppModel
    var onDismiss: (() -> Void)? = nil

    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var containerWidth: CGFloat = 0
    @State private var working = false
    @State private var smokeReport: UnkernelSmokeReport?
    @State private var statusError: String?
    @State private var confirmRestart = false

    private static let jetsamLineMB = 1536

    private var compactMetrics: Bool {
        containerWidth > 0 && containerWidth < 310
    }

    private var store: UnkernelStore { model.unkernel }
    private var snap: UnkernelSnapshot { store.snapshot }
    private var profile: UnkernelProfile { model.settings.unkernelProfile }
    private var allowLanEgress: Bool { model.settings.unkernelAllowLanEgress }

    private var needsRootfsSetup: Bool {
        snap.isSupported && (snap.state == .imageMissing || store.installedImageList.isEmpty)
    }

    private var hasActiveWork: Bool {
        !snap.activePTYs.filter({ !$0.exited }).isEmpty
            || store.acp.snapshot.isActive
            || store.activities.contains(where: \.running)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                headerRow

                if needsRootfsSetup {
                    TerminalRootfsSetupCard(model: model, compact: true)
                }

                ramCard

                llmStatusCard

                jitStatsCard

                servicesCard

                imagesCard

                actionsSection

                if let statusError {
                    Text(statusError)
                        .font(CobaltType.captionSmall)
                        .foregroundStyle(CobaltColor.errorText)
                }

                if let smokeReport {
                    smokeSummaryCard(smokeReport)
                }
            }
            .padding(compactMetrics ? 12 : 16)
        }
        .background(CobaltColor.bg)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
            if abs(width - containerWidth) > 1 {
                containerWidth = width
            }
        }
        .task {
            await store.refreshInstalledImages()
        }
        .task {
            while !Task.isCancelled {
                await store.refreshStats()
                try? await Task.sleep(for: .seconds(3))
            }
        }
        .confirmationDialog(
            "restart linux vm?",
            isPresented: $confirmRestart,
            titleVisibility: .visible
        ) {
            Button("restart vm (reclaim ram)", role: .destructive) {
                Task { await runRestart() }
            }
            Button("cancel", role: .cancel) {}
        } message: {
            Text("open shells, active fx chats, and running mcp commands will be interrupted to reclaim memory.")
        }
    }

    // MARK: - Header

    private var headerRow: some View {
        HStack(alignment: .center, spacing: 10) {
            Circle()
                .fill(stateColor)
                .frame(width: 9, height: 9)

            VStack(alignment: .leading, spacing: 2) {
                Text("runtime inspector")
                    .font(CobaltType.bodySemibold)
                    .foregroundStyle(CobaltColor.text)
                Text("\(stateDisplayLabel) · \(snap.profile.rawValue) · \(snap.cpus) cpu")
                    .font(CobaltType.captionSmall)
                    .foregroundStyle(CobaltColor.caption)
                    .monospacedDigit()
            }

            Spacer(minLength: 4)

            if let onDismiss {
                CloseButton(cancels: true, action: onDismiss)
            }
        }
    }

    // MARK: - RAM Gauge vs 1.5 GB Jetsam Line

    private var ramCard: some View {
        let capMB = max(1, snap.memoryCapMB)
        let jetsamMB = snap.jetsamLimitMB ?? Self.jetsamLineMB
        let ratio = min(1.0, Double(snap.ramMB) / Double(Self.jetsamLineMB))
        let barColor: Color = ratio > 0.75 ? CobaltColor.errorText : (ratio > 0.5 ? CobaltColor.collection : CobaltColor.success)
        let memoryLabel = compactMetrics
            ? "\(snap.ramMB)m / 1.5g"
            : "\(snap.ramMB) mb / \(Self.jetsamLineMB) mb jetsam"

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Label("memory", systemImage: "memorychip")
                    .font(CobaltType.caption)
                    .foregroundStyle(CobaltColor.caption)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(memoryLabel)
                    .font(CobaltType.captionSmall)
                    .foregroundStyle(CobaltColor.text)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(CobaltColor.elevated)
                    Capsule()
                        .fill(barColor)
                        .frame(width: max(4, geo.size.width * ratio))
                }
            }
            .frame(height: 6)

            HStack(spacing: 6) {
                Text(compactMetrics ? "cap \(capMB)m" : "guest cap \(capMB) mb")
                    .font(CobaltType.badge)
                    .foregroundStyle(CobaltColor.caption)
                    .monospacedDigit()
                    .lineLimit(1)
                Spacer(minLength: 4)
                if let kernel = snap.kernelVersion, !kernel.isEmpty {
                    Text(compactMetrics ? kernel.replacingOccurrences(of: "Linux ", with: "").lowercased() : kernel.lowercased())
                        .font(CobaltType.badge)
                        .foregroundStyle(CobaltColor.caption)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .minimumScaleFactor(0.85)
                } else {
                    Text(compactMetrics ? "os \(jetsamMB)m" : "os headroom \(jetsamMB) mb")
                        .font(CobaltType.badge)
                        .foregroundStyle(CobaltColor.caption)
                        .monospacedDigit()
                        .lineLimit(1)
                }
            }
        }
        .padding(compactMetrics ? 10 : 12)
        .background(CobaltColor.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - Active Local LLM Status

    private var llmStatusCard: some View {
        let preset = model.settings.unkernelLLMPreset
        let llm = store.llmStatus
        let ready = TerminalLLMStatusFormatter.isReady(preset: preset, status: llm)
        let detail = compactMetrics
            ? TerminalLLMStatusFormatter.shortBadge(preset: preset, status: llm)
            : TerminalLLMStatusFormatter.detailedLabel(preset: preset, status: llm)
        let liveBadge = TerminalLLMStatusFormatter.livePhaseBadge(status: llm)
        let hasErr = TerminalLLMStatusFormatter.hasError(status: llm)

        let badgeText: String = {
            if let liveBadge { return liveBadge }
            if hasErr { return compactMetrics ? "error" : "llm error" }
            if let tps = llm.turnTelemetry.lastTokensPerSecond, tps > 0, ready {
                return String(format: "%.1f tok/s", tps)
            }
            return ready ? "ready" : "standby"
        }()

        let badgeColor: Color = {
            if hasErr { return CobaltColor.errorText }
            if llm.turnTelemetry.phase.isInFlight { return CobaltColor.collection }
            return ready ? CobaltColor.success : CobaltColor.collection
        }()

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Label(compactMetrics ? "local llm" : "local llm (fx)", systemImage: "sparkles")
                    .font(CobaltType.caption)
                    .foregroundStyle(CobaltColor.caption)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(badgeText)
                    .font(CobaltType.badge)
                    .foregroundStyle(badgeColor)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }

            Text(detail)
                .font(CobaltType.captionSmall)
                .foregroundStyle(CobaltColor.text)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                if llm.running, llm.port > 0 {
                    Text(compactMetrics ? ":\(llm.port)" : "loopback :\(llm.port)")
                        .font(CobaltType.badge)
                        .foregroundStyle(CobaltColor.caption)
                        .monospacedDigit()
                        .lineLimit(1)
                }
                if llm.requestsServed > 0 {
                    Text(compactMetrics ? "\(llm.requestsServed) reqs" : "\(llm.requestsServed) \(llm.requestsServed == 1 ? "request" : "requests")")
                        .font(CobaltType.badge)
                        .foregroundStyle(CobaltColor.caption)
                        .monospacedDigit()
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }

            if let err = llm.lastError, !err.isEmpty {
                Text(err.lowercased())
                    .font(CobaltType.badge)
                    .foregroundStyle(CobaltColor.errorText)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }

            if llm.mlxStatus.loadedInMemory || hasErr {
                AboutFlow(spacing: 6) {
                    if llm.mlxStatus.loadedInMemory {
                        Button {
                            Task {
                                await model.localModels.evictLoadedWeights()
                                await store.refreshLLMStatus()
                            }
                        } label: {
                            Label("unload weights", systemImage: "eject.fill")
                                .font(CobaltType.badge)
                                .foregroundStyle(CobaltColor.collection)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(CobaltColor.row, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("terminal.runtime.unloadWeights")
                    }

                    if hasErr {
                        Button {
                            Task { await store.clearLLMError() }
                        } label: {
                            Label("clear error", systemImage: "xmark.circle")
                                .font(CobaltType.badge)
                                .foregroundStyle(CobaltColor.caption)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(CobaltColor.row, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("terminal.runtime.clearError")
                    }
                }
                .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(compactMetrics ? 10 : 12)
        .background(CobaltColor.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - JIT Stats

    private var jitStatsCard: some View {
        let jit = snap.jitStats
        let columns = DuoGrid.fixedGridItems(compact: 2, regular: 2, spacing: 6, sizeClass: sizeClass)

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Label("wasm jit", systemImage: "cpu")
                    .font(CobaltType.caption)
                    .foregroundStyle(CobaltColor.caption)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(jit.enabled ? (compactMetrics ? "on" : "enabled") : "idle")
                    .font(CobaltType.badge)
                    .foregroundStyle(jit.enabled ? CobaltColor.success : CobaltColor.caption)
                    .lineLimit(1)
            }

            LazyVGrid(columns: columns, spacing: 6) {
                statCell("compiled", "\(jit.compiled)")
                statCell("retained", "\(jit.retained)")
                statCell("gc nudges", "\(jit.gcNudges)")
                statCell("live / max", "\(jit.live) / \(jit.maxLive)")
            }
        }
        .padding(compactMetrics ? 10 : 12)
        .background(CobaltColor.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func statCell(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(CobaltType.badge)
                .foregroundStyle(CobaltColor.caption)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Text(value)
                .font(CobaltType.bodyMedium)
                .foregroundStyle(CobaltColor.text)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(compactMetrics ? 7 : 8)
        .background(CobaltColor.row, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    // MARK: - Services

    private var servicesCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("guest services", systemImage: "gearshape.2")
                .font(CobaltType.caption)
                .foregroundStyle(CobaltColor.caption)

            if snap.services.runningServices.isEmpty && !snap.services.helperReady {
                Text("no services running yet")
                    .font(CobaltType.captionSmall)
                    .foregroundStyle(CobaltColor.caption)
            } else {
                let names = snap.services.runningServices.isEmpty ? ["helper"] : snap.services.runningServices
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(names, id: \.self) { name in
                            Text(name.lowercased())
                                .font(CobaltType.pill)
                                .foregroundStyle(CobaltColor.success)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(CobaltColor.row, in: Capsule())
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(CobaltColor.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - Installed Images

    private var imagesCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label("installed .erofs images", systemImage: "internaldrive")
                    .font(CobaltType.caption)
                    .foregroundStyle(CobaltColor.caption)
                Spacer()
                Button {
                    Task { await store.refreshInstalledImages() }
                } label: {
                    Label("refresh", systemImage: Symbol.retry)
                        .labelStyle(.iconOnly)
                        .font(.system(size: 12))
                        .foregroundStyle(CobaltColor.caption)
                        .frame(minWidth: 30, minHeight: 30)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }

            if store.installedImageList.isEmpty {
                Text("no .erofs rootfs images installed yet")
                    .font(CobaltType.captionSmall)
                    .foregroundStyle(CobaltColor.collection)
            } else {
                ForEach(store.installedImageList) { img in
                    HStack {
                        Text(img.name)
                            .font(CobaltType.captionSmall)
                            .foregroundStyle(CobaltColor.text)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Text(Copy.storage(img.bytes))
                            .font(CobaltType.badge)
                            .foregroundStyle(CobaltColor.caption)
                            .monospacedDigit()
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(CobaltColor.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - Actions

    private var actionsSection: some View {
        VStack(spacing: 8) {
            if !snap.state.isReady && !needsRootfsSetup {
                Button {
                    Task { await runBoot() }
                } label: {
                    Label("boot", systemImage: "play.fill")
                }
                .buttonStyle(.cobaltPrimary())
                .disabled(working || !snap.isSupported)
            }

            Button {
                if hasActiveWork {
                    confirmRestart = true
                } else {
                    Task { await runRestart() }
                }
            } label: {
                Label("restart vm (reclaim ram)", systemImage: Symbol.retry)
            }
            .buttonStyle(.cobaltSecondary())
            .disabled(working || !snap.isSupported || needsRootfsSetup)

            Button {
                Task { await runSmoke() }
            } label: {
                Label(working ? "running…" : "run smoke test", systemImage: "checkmark.shield")
            }
            .buttonStyle(.cobaltSecondary())
            .disabled(working || !snap.isSupported || needsRootfsSetup)
        }
    }

    private func smokeSummaryCard(_ report: UnkernelSmokeReport) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(
                    report.ok ? "smoke test passed" : "smoke test failed",
                    systemImage: report.ok ? Symbol.done : Symbol.error
                )
                .font(CobaltType.caption)
                .foregroundStyle(report.ok ? CobaltColor.success : CobaltColor.errorText)
                Spacer()
                if let mips = report.jitMips {
                    Text("\(Int(mips.rounded())) mips")
                        .font(CobaltType.badge)
                        .foregroundStyle(CobaltColor.caption)
                        .monospacedDigit()
                }
            }

            ForEach(report.checks) { check in
                HStack(spacing: 6) {
                    Image(systemName: check.ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(check.ok ? CobaltColor.success : CobaltColor.errorText)
                    Text(check.title.lowercased())
                        .font(CobaltType.captionSmall)
                        .foregroundStyle(CobaltColor.text)
                    Spacer()
                    Text(check.headline.lowercased())
                        .font(CobaltType.badge)
                        .foregroundStyle(CobaltColor.caption)
                        .monospacedDigit()
                }
            }

            if let err = report.error, !err.isEmpty {
                Text(err.lowercased())
                    .font(CobaltType.captionSmall)
                    .foregroundStyle(CobaltColor.errorText)
            }
        }
        .padding(12)
        .background(CobaltColor.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var stateDisplayLabel: String {
        switch snap.state {
        case .imageMissing: "setup needed"
        case .running, .warm: "warm"
        case .booting: "booting"
        case .cold: "cold"
        case .suspended: "sleeping"
        case .throttled: "throttled"
        case .crashed: "crashed"
        case .unsupported: "unsupported"
        }
    }

    private var stateColor: Color {
        switch snap.state {
        case .running, .warm: CobaltColor.success
        case .booting, .imageMissing: CobaltColor.collection
        case .crashed, .throttled, .unsupported: CobaltColor.errorText
        case .cold, .suspended: CobaltColor.caption
        }
    }

    private func runBoot() async {
        working = true
        statusError = nil
        defer { working = false }
        do {
            _ = try await store.boot(profile: profile, allowLanEgress: allowLanEgress)
        } catch {
            statusError = error.localizedDescription.lowercased()
        }
    }

    private func runRestart() async {
        working = true
        statusError = nil
        defer { working = false }
        do {
            _ = try await store.restart(profile: profile)
        } catch {
            statusError = error.localizedDescription.lowercased()
        }
    }

    private func runSmoke() async {
        working = true
        statusError = nil
        defer { working = false }
        do {
            smokeReport = try await store.runSmokeTest()
        } catch {
            statusError = error.localizedDescription.lowercased()
        }
    }
}
