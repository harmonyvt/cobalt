import Foundation
#if canImport(Darwin)
import Darwin
#endif

// MARK: - Curated Local Model Descriptor

/// Capability badge shown on a curated local model row in the Model Picker.
public enum LocalModelBadge: String, Sendable, Equatable, Codable, Hashable {
    case builtIn = "built-in"
    case recommended
    case bestOnDuo = "best on duo"
    case fast
    case ultraLight = "ultra-light"
    case macOnly = "mac"
}

/// Device RAM tier used to gate and recommend models cleanly across 8 GB iPhones,
/// 12 GB iPhone Duo / 17 Pro / 18 Pro / Air, and 16–24+ GB Apple Silicon Macs.
public enum LocalModelDeviceTier: String, Sendable, Equatable, Codable {
    case phone8GB
    case phone12GBDuo
    case mac16GB
    case mac24GBPlus

    public var label: String {
        switch self {
        case .phone8GB: return "iphone · 8 gb"
        case .phone12GBDuo: return "iphone duo · 12 gb"
        case .mac16GB: return "apple silicon · 16 gb"
        case .mac24GBPlus: return "apple silicon · 24 gb+"
        }
    }
}

/// Hardware memory snapshot used by the Model Picker and Jetsam pre-load checks.
public struct LocalModelDeviceProfile: Sendable, Equatable, Codable {
    public let physicalMemoryBytes: UInt64
    public let availableProcessMemoryBytes: UInt64?
    public let estimatedProcessCeilingBytes: UInt64
    public let tier: LocalModelDeviceTier
    public let isMac: Bool

    public init(
        physicalMemoryBytes: UInt64,
        availableProcessMemoryBytes: UInt64?,
        estimatedProcessCeilingBytes: UInt64,
        tier: LocalModelDeviceTier,
        isMac: Bool
    ) {
        self.physicalMemoryBytes = physicalMemoryBytes
        self.availableProcessMemoryBytes = availableProcessMemoryBytes
        self.estimatedProcessCeilingBytes = estimatedProcessCeilingBytes
        self.tier = tier
        self.isMac = isMac
    }

    public var physicalMemoryGB: Double {
        Double(physicalMemoryBytes) / 1_073_741_824.0
    }

    public var estimatedProcessCeilingGB: Double {
        Double(estimatedProcessCeilingBytes) / 1_073_741_824.0
    }

    public var chipLabel: String {
        let roundedGB = Int((physicalMemoryGB).rounded())
        #if os(macOS)
        return "mac · \(roundedGB) gb"
        #else
        if tier == .phone12GBDuo {
            return "iphone duo · \(max(12, roundedGB)) gb"
        }
        return "iphone · \(max(8, roundedGB)) gb"
        #endif
    }

    /// Reads current device memory and iOS `os_proc_available_memory()` headroom.
    public static func current() -> LocalModelDeviceProfile {
        let physical = ProcessInfo.processInfo.physicalMemory
        #if os(macOS)
        let isMac = true
        let available: UInt64? = nil
        #else
        let isMac = false
        let availableBytes = UInt64(os_proc_available_memory())
        let available: UInt64? = availableBytes > 0 ? availableBytes : nil
        #endif
        return from(physicalMemoryBytes: physical, availableProcessMemoryBytes: available, isMac: isMac)
    }

    public static func from(
        physicalMemoryBytes: UInt64,
        availableProcessMemoryBytes: UInt64? = nil,
        isMac: Bool
    ) -> LocalModelDeviceProfile {
        let gb = Double(physicalMemoryBytes) / 1_073_741_824.0
        let tier: LocalModelDeviceTier
        let ceilingGB: Double
        if isMac || gb >= 15.0 {
            tier = gb >= 22.0 ? .mac24GBPlus : .mac16GB
            ceilingGB = max(8.0, gb * 0.72)
        } else if gb >= 10.0 {
            // 12 GB phones (iPhone Duo ~11.30 GB reported, 17 Pro / 18 Pro / Air):
            // ~6 GB per-process ceiling with `increased-memory-limit`.
            tier = .phone12GBDuo
            ceilingGB = 6.0
        } else {
            // 8 GB phones (iPhone 15 Pro / 16 Pro): conservative ~4.5 GB app ceiling.
            tier = .phone8GB
            ceilingGB = 4.5
        }
        return LocalModelDeviceProfile(
            physicalMemoryBytes: physicalMemoryBytes,
            availableProcessMemoryBytes: availableProcessMemoryBytes,
            estimatedProcessCeilingBytes: UInt64(ceilingGB * 1_073_741_824.0),
            tier: tier,
            isMac: isMac
        )
    }
}

/// Static + custom descriptor for a local on-device model.
public struct LocalModelDescriptor: Sendable, Equatable, Identifiable, Codable, Hashable {
    public let id: String
    public let displayName: String
    public let vendor: String
    public let repoID: String
    public let pinnedRevision: String
    public let estimatedDownloadBytes: Int64
    public let estimatedWeightsRAMBytes: Int64
    public let estimatedKV8KBytes: Int64
    public let estimatedKV16KBytes: Int64
    public let minPhysicalRAMGB: Double
    public let maxContextWindow: Int
    public let supportsVision: Bool
    public let supportsThinking: Bool
    public let supportsTools: Bool
    public let highCPUWarning: Bool
    public let licenseLabel: String
    public let parserHint: String
    public let badge: LocalModelBadge?
    public let summary: String
    public let isBuiltIn: Bool
    public let isCustom: Bool
    public let isVLM: Bool

    public init(
        id: String,
        displayName: String,
        vendor: String,
        repoID: String,
        pinnedRevision: String = "main",
        estimatedDownloadBytes: Int64,
        estimatedWeightsRAMBytes: Int64,
        estimatedKV8KBytes: Int64,
        estimatedKV16KBytes: Int64,
        minPhysicalRAMGB: Double,
        maxContextWindow: Int,
        supportsVision: Bool,
        supportsThinking: Bool,
        supportsTools: Bool,
        highCPUWarning: Bool = false,
        licenseLabel: String,
        parserHint: String,
        badge: LocalModelBadge? = nil,
        summary: String,
        isBuiltIn: Bool = false,
        isCustom: Bool = false,
        isVLM: Bool = false
    ) {
        self.id = id
        self.displayName = displayName
        self.vendor = vendor
        self.repoID = repoID
        self.pinnedRevision = pinnedRevision
        self.estimatedDownloadBytes = estimatedDownloadBytes
        self.estimatedWeightsRAMBytes = estimatedWeightsRAMBytes
        self.estimatedKV8KBytes = estimatedKV8KBytes
        self.estimatedKV16KBytes = estimatedKV16KBytes
        self.minPhysicalRAMGB = minPhysicalRAMGB
        self.maxContextWindow = maxContextWindow
        self.supportsVision = supportsVision
        self.supportsThinking = supportsThinking
        self.supportsTools = supportsTools
        self.highCPUWarning = highCPUWarning
        self.licenseLabel = licenseLabel
        self.parserHint = parserHint
        self.badge = badge
        self.summary = summary
        self.isBuiltIn = isBuiltIn
        self.isCustom = isCustom
        self.isVLM = isVLM
    }

    public var estimatedDownloadGB: Double {
        Double(estimatedDownloadBytes) / 1_000_000_000.0
    }

    public func estimatedProcessRAMBytes(contextCap: Int) -> Int64 {
        let appBase: Int64 = 268_435_456 // ~256 MB Cobalt SwiftUI host baseline
        let kv = contextCap >= 16_384 ? estimatedKV16KBytes : estimatedKV8KBytes
        return appBase + estimatedWeightsRAMBytes + kv
    }

    /// True if this device's physical RAM meets the model's minimum tier.
    public func isSupported(on profile: LocalModelDeviceProfile) -> Bool {
        if isBuiltIn { return true }
        // Use 0.92 tolerance because 12 GB iPhones report ~11.30 GB to `physicalMemory`.
        return profile.physicalMemoryGB >= (minPhysicalRAMGB * 0.92)
    }

    /// Creates a custom user-entered Hugging Face MLX model descriptor.
    public static func custom(repoID: String) -> LocalModelDescriptor? {
        let trimmed = repoID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.contains("/"),
              !trimmed.contains(".."),
              !trimmed.contains(" "),
              trimmed.split(separator: "/").count == 2
        else {
            return nil
        }
        let parts = trimmed.split(separator: "/")
        let org = String(parts[0])
        let name = String(parts[1])
        let lower = trimmed.lowercased()
        let isVLM = lower.contains("vl") || lower.contains("bonsai") || lower.contains("ministral") || lower.contains("qwen3.5") || lower.contains("gemma-4")
        let slug = "custom-" + trimmed.lowercased().replacingOccurrences(of: "/", with: "-")
        return LocalModelDescriptor(
            id: slug,
            displayName: name.lowercased(),
            vendor: org.lowercased(),
            repoID: trimmed,
            pinnedRevision: "main",
            estimatedDownloadBytes: 2_000_000_000,
            estimatedWeightsRAMBytes: 2_200_000_000,
            estimatedKV8KBytes: 800_000_000,
            estimatedKV16KBytes: 1_400_000_000,
            minPhysicalRAMGB: 8,
            maxContextWindow: 32_768,
            supportsVision: isVLM,
            supportsThinking: lower.contains("think") || lower.contains("bonsai") || lower.contains("lfm3") || lower.contains("qwen3"),
            supportsTools: true,
            highCPUWarning: false,
            licenseLabel: "See HF model card",
            parserHint: "mlx-swift-lm (auto)",
            badge: nil,
            summary: "custom hugging face mlx repository downloaded via background urlsession.",
            isBuiltIn: false,
            isCustom: true,
            isVLM: isVLM
        )
    }
}

// MARK: - Curated Catalog

public enum LocalModelCatalog: Sendable {
    public static let appleBuiltInID = "apple-on-device"
    public static let defaultDuoModelID = "ternary-bonsai-2-4b"

    public static let curated: [LocalModelDescriptor] = [
        LocalModelDescriptor(
            id: appleBuiltInID,
            displayName: "apple on-device",
            vendor: "apple",
            repoID: "SystemLanguageModel.default",
            estimatedDownloadBytes: 0,
            estimatedWeightsRAMBytes: 0,
            estimatedKV8KBytes: 0,
            estimatedKV16KBytes: 0,
            minPhysicalRAMGB: 8,
            maxContextWindow: 8_192,
            supportsVision: true,
            supportsThinking: false,
            supportsTools: true,
            highCPUWarning: false,
            licenseLabel: "Apple SDK (iOS 27)",
            parserHint: "FoundationModels native",
            badge: .builtIn,
            summary: "runs in apple's system daemon with 0 mb app jetsam. instant startup and always safe beside unkernel.",
            isBuiltIn: true,
            isVLM: true
        ),
        LocalModelDescriptor(
            id: "ternary-bonsai-2-4b",
            displayName: "ternary bonsai 2 (4b)",
            vendor: "prismml",
            repoID: "prism-ml/Ternary-Bonsai-2-4B-mlx-2bit",
            estimatedDownloadBytes: 2_050_000_000,
            estimatedWeightsRAMBytes: 2_250_000_000,
            estimatedKV8KBytes: 750_000_000,
            estimatedKV16KBytes: 1_350_000_000,
            minPhysicalRAMGB: 8,
            maxContextWindow: 262_144,
            supportsVision: true,
            supportsThinking: true,
            supportsTools: true,
            highCPUWarning: false,
            licenseLabel: "Apache 2.0",
            parserHint: "mlx-swift-lm (.qwen35)",
            badge: .recommended,
            summary: "1.58-bit hadamard ternary qwen 3.5 4b + fp16 vision tower. best balance of tools, vision, and jetsam headroom on duo.",
            isVLM: true
        ),
        LocalModelDescriptor(
            id: "ternary-bonsai-2-9b",
            displayName: "ternary bonsai 2 (9b)",
            vendor: "prismml",
            repoID: "prism-ml/Ternary-Bonsai-2-9B-mlx-2bit",
            estimatedDownloadBytes: 3_460_000_000,
            estimatedWeightsRAMBytes: 3_650_000_000,
            estimatedKV8KBytes: 1_050_000_000,
            estimatedKV16KBytes: 1_550_000_000,
            minPhysicalRAMGB: 12,
            maxContextWindow: 262_144,
            supportsVision: true,
            supportsThinking: true,
            supportsTools: true,
            highCPUWarning: true,
            licenseLabel: "Apache 2.0",
            parserHint: "mlx-swift-lm (.qwen35)",
            badge: .bestOnDuo,
            summary: "flagship 9b model compressed to fit a 12 gb phone process cap. best offline coding & reasoning on iphone duo.",
            isVLM: true
        ),
        LocalModelDescriptor(
            id: "qwen35-2b",
            displayName: "qwen 3.5 (2b)",
            vendor: "qwen",
            repoID: "mlx-community/Qwen3.5-2B-MLX-4bit",
            estimatedDownloadBytes: 1_720_000_000,
            estimatedWeightsRAMBytes: 1_850_000_000,
            estimatedKV8KBytes: 550_000_000,
            estimatedKV16KBytes: 950_000_000,
            minPhysicalRAMGB: 8,
            maxContextWindow: 262_144,
            supportsVision: true,
            supportsThinking: true,
            supportsTools: true,
            highCPUWarning: false,
            licenseLabel: "Apache 2.0",
            parserHint: "mlx-swift-lm (.qwen35)",
            badge: .fast,
            summary: "fast all-rounder for capystore photo/frame captioning and chat with low thermal load.",
            isVLM: true
        ),
        LocalModelDescriptor(
            id: "lfm3-1.7b",
            displayName: "lfm 3 (1.7b)",
            vendor: "liquid ai",
            repoID: "LiquidAI/LFM3-1.7B-MLX-4bit",
            estimatedDownloadBytes: 970_000_000,
            estimatedWeightsRAMBytes: 1_080_000_000,
            estimatedKV8KBytes: 280_000_000,
            estimatedKV16KBytes: 520_000_000,
            minPhysicalRAMGB: 8,
            maxContextWindow: 262_144,
            supportsVision: false,
            supportsThinking: true,
            supportsTools: true,
            highCPUWarning: false,
            licenseLabel: "LFM Open v1.0 (<$10M rev)",
            parserHint: "mlx-swift-lm (lfm3)",
            badge: .ultraLight,
            summary: "ultra-light tri-hybrid (only 6/24 layers cache kv). fast structured json & tool calls beside unkernel.",
            isVLM: false
        ),
        LocalModelDescriptor(
            id: "lfm25-vl-1.6b",
            displayName: "lfm 2.5 vl (1.6b)",
            vendor: "liquid ai",
            repoID: "mlx-community/LFM2.5-VL-1.6B-4bit",
            estimatedDownloadBytes: 1_150_000_000,
            estimatedWeightsRAMBytes: 1_280_000_000,
            estimatedKV8KBytes: 360_000_000,
            estimatedKV16KBytes: 640_000_000,
            minPhysicalRAMGB: 8,
            maxContextWindow: 32_768,
            supportsVision: true,
            supportsThinking: false,
            supportsTools: true,
            highCPUWarning: false,
            licenseLabel: "LFM Open v1.0 (<$10M rev)",
            parserHint: "mlx-swift-lm (lfm2_vl)",
            badge: .fast,
            summary: "compact multilingual liquid vision model supported natively in mlx-swift-lm today.",
            isVLM: true
        ),
        LocalModelDescriptor(
            id: "ministral-3-3b",
            displayName: "ministral 3 (3b)",
            vendor: "mistral ai",
            repoID: "mlx-community/Ministral-3-3B-Instruct-2512-4bit",
            estimatedDownloadBytes: 2_640_000_000,
            estimatedWeightsRAMBytes: 2_850_000_000,
            estimatedKV8KBytes: 850_000_000,
            estimatedKV16KBytes: 1_450_000_000,
            minPhysicalRAMGB: 10,
            maxContextWindow: 262_144,
            supportsVision: true,
            supportsThinking: false,
            supportsTools: true,
            highCPUWarning: false,
            licenseLabel: "Apache 2.0",
            parserHint: "mlx-swift-lm (.mistral)",
            badge: nil,
            summary: "edge-optimized multimodal instruct model with crisp schema adherence at low temperature.",
            isVLM: true
        ),
        LocalModelDescriptor(
            id: "qwen35-4b",
            displayName: "qwen 3.5 (4b)",
            vendor: "qwen",
            repoID: "mlx-community/Qwen3.5-4B-MLX-4bit",
            estimatedDownloadBytes: 3_060_000_000,
            estimatedWeightsRAMBytes: 3_250_000_000,
            estimatedKV8KBytes: 850_000_000,
            estimatedKV16KBytes: 1_450_000_000,
            minPhysicalRAMGB: 10,
            maxContextWindow: 262_144,
            supportsVision: true,
            supportsThinking: true,
            supportsTools: true,
            highCPUWarning: false,
            licenseLabel: "Apache 2.0",
            parserHint: "mlx-swift-lm (.qwen35)",
            badge: nil,
            summary: "full 4-bit qwen 3.5 4b without ternary compression. strong vision and offline tool calling on duo.",
            isVLM: true
        ),
        LocalModelDescriptor(
            id: "qwen35-0.8b",
            displayName: "qwen 3.5 (0.8b)",
            vendor: "qwen",
            repoID: "mlx-community/Qwen3.5-0.8B-MLX-4bit",
            estimatedDownloadBytes: 560_000_000,
            estimatedWeightsRAMBytes: 680_000_000,
            estimatedKV8KBytes: 240_000_000,
            estimatedKV16KBytes: 420_000_000,
            minPhysicalRAMGB: 8,
            maxContextWindow: 262_144,
            supportsVision: true,
            supportsThinking: false,
            supportsTools: false,
            highCPUWarning: false,
            licenseLabel: "Apache 2.0",
            parserHint: "mlx-swift-lm (.qwen35)",
            badge: .ultraLight,
            summary: "tiny apache vision + chat fallback that fits any iphone alongside unkernel.",
            isVLM: true
        ),
        LocalModelDescriptor(
            id: "qwen35-9b",
            displayName: "qwen 3.5 (9b)",
            vendor: "qwen",
            repoID: "mlx-community/Qwen3.5-9B-MLX-4bit",
            estimatedDownloadBytes: 6_000_000_000,
            estimatedWeightsRAMBytes: 6_400_000_000,
            estimatedKV8KBytes: 1_200_000_000,
            estimatedKV16KBytes: 2_100_000_000,
            minPhysicalRAMGB: 16,
            maxContextWindow: 262_144,
            supportsVision: true,
            supportsThinking: true,
            supportsTools: true,
            highCPUWarning: false,
            licenseLabel: "Apache 2.0",
            parserHint: "mlx-swift-lm (.qwen35)",
            badge: .macOnly,
            summary: "full 4-bit 9b vision + coding model for 16 gb+ macs.",
            isVLM: true
        ),
        LocalModelDescriptor(
            id: "bonsai-2.5-27b",
            displayName: "ternary bonsai 2.5 (27b)",
            vendor: "prismml",
            repoID: "prism-ml/Ternary-Bonsai-2.5-27B-mlx-2bit",
            estimatedDownloadBytes: 8_600_000_000,
            estimatedWeightsRAMBytes: 9_100_000_000,
            estimatedKV8KBytes: 1_600_000_000,
            estimatedKV16KBytes: 2_800_000_000,
            minPhysicalRAMGB: 24,
            maxContextWindow: 262_144,
            supportsVision: true,
            supportsThinking: true,
            supportsTools: true,
            highCPUWarning: false,
            licenseLabel: "Apache 2.0",
            parserHint: "mlx-swift-lm (.qwen35)",
            badge: .macOnly,
            summary: "27b ternary multimodal powerhouse for 24 gb+ apple silicon macs.",
            isVLM: true
        ),
    ]

    public static func descriptor(for id: String, custom: [LocalModelDescriptor] = []) -> LocalModelDescriptor? {
        if let hit = curated.first(where: { $0.id == id }) {
            return hit
        }
        return custom.first(where: { $0.id == id })
    }
}

// MARK: - Download & Library Snapshots (Rule 2 Equality-Gated)

public enum LocalModelInstallPhase: String, Sendable, Equatable, Codable {
    case available
    case resolving
    case downloading
    case paused
    case verifying
    case installed
    case failed
}

public struct LocalModelItemState: Sendable, Equatable, Identifiable, Codable {
    public let descriptor: LocalModelDescriptor
    public var phase: LocalModelInstallPhase
    public var bytesReceived: Int64
    public var totalBytes: Int64
    public var filesCompleted: Int
    public var filesTotal: Int
    public var verifyProgress: Double
    public var hasResumeData: Bool
    public var installedBytesOnDisk: Int64
    public var installedDirectoryPath: String?
    public var resolvedRevision: String?
    public var errorMessage: String?
    public var waitingForWiFi: Bool

    public var id: String { descriptor.id }

    public init(
        descriptor: LocalModelDescriptor,
        phase: LocalModelInstallPhase = .available,
        bytesReceived: Int64 = 0,
        totalBytes: Int64 = 0,
        filesCompleted: Int = 0,
        filesTotal: Int = 0,
        verifyProgress: Double = 0,
        hasResumeData: Bool = false,
        installedBytesOnDisk: Int64 = 0,
        installedDirectoryPath: String? = nil,
        resolvedRevision: String? = nil,
        errorMessage: String? = nil,
        waitingForWiFi: Bool = false
    ) {
        self.descriptor = descriptor
        self.phase = phase
        self.bytesReceived = bytesReceived
        self.totalBytes = totalBytes
        self.filesCompleted = filesCompleted
        self.filesTotal = filesTotal
        self.verifyProgress = verifyProgress
        self.hasResumeData = hasResumeData
        self.installedBytesOnDisk = installedBytesOnDisk
        self.installedDirectoryPath = installedDirectoryPath
        self.resolvedRevision = resolvedRevision
        self.errorMessage = errorMessage
        self.waitingForWiFi = waitingForWiFi
    }

    public var downloadProgress: Double {
        let denom = totalBytes > 0 ? totalBytes : descriptor.estimatedDownloadBytes
        guard denom > 0 else { return phase == .installed ? 1 : 0 }
        return min(1, max(0, Double(bytesReceived) / Double(denom)))
    }

    public var isInFlight: Bool {
        phase == .resolving || phase == .downloading || phase == .verifying
    }

    public var installedDirectoryURL: URL? {
        guard let installedDirectoryPath, !installedDirectoryPath.isEmpty else { return nil }
        return URL(fileURLWithPath: installedDirectoryPath, isDirectory: true)
    }
}

public struct LocalModelLibrarySnapshot: Sendable, Equatable {
    public var device: LocalModelDeviceProfile
    public var items: [LocalModelItemState]
    public var totalInstalledBytes: Int64
    public var loadedModelID: String?
    public var activeDownloadCount: Int

    public init(
        device: LocalModelDeviceProfile = .current(),
        items: [LocalModelItemState] = [],
        totalInstalledBytes: Int64 = 0,
        loadedModelID: String? = nil,
        activeDownloadCount: Int = 0
    ) {
        self.device = device
        self.items = items
        self.totalInstalledBytes = totalInstalledBytes
        self.loadedModelID = loadedModelID
        self.activeDownloadCount = activeDownloadCount
    }

    public func item(for id: String) -> LocalModelItemState? {
        items.first(where: { $0.id == id })
    }

    public var installedModels: [LocalModelItemState] {
        items.filter { $0.phase == .installed }
    }

    public static let empty = LocalModelLibrarySnapshot(
        device: .current(),
        items: LocalModelCatalog.curated.map {
            LocalModelItemState(
                descriptor: $0,
                phase: $0.isBuiltIn ? .installed : .available,
                totalBytes: $0.estimatedDownloadBytes
            )
        }
    )
}
