import Foundation

/// Where a started chat runs (Mac `chatMachine.ts` `EnvironmentKind`).
public enum AgentChatMachineKind: String, Hashable, Sendable, Codable {
    case local
    case cloud
    case ssh

    /// SF Symbol shown for the environment when the chip is in `.ready` state (no green dot).
    public var symbolName: String {
        switch self {
        case .local: "desktopcomputer"
        case .cloud: "cloud"
        case .ssh: "server.rack"
        }
    }
}

/// Hardware size of a Cloud machine (`AccountCloud` `size` field).
public struct AgentCloudMachineSpec: Hashable, Sendable, Codable {
    public var cpu: Int
    public var memoryMB: Int
    public var diskMB: Int

    public init(cpu: Int, memoryMB: Int, diskMB: Int) {
        self.cpu = cpu
        self.memoryMB = memoryMB
        self.diskMB = diskMB
    }

    /// Mac `machineSpecsText` formatting: e.g. `"4 vCPU · 16 GB · 50 GB disk"`.
    public var formattedSpecs: String? {
        var parts: [String] = []
        if cpu > 0 {
            let cpuFormat = String(
                localized: "mobile.agentChat.machineCard.specCpu",
                defaultValue: "%lld vCPU",
                bundle: .module
            )
            parts.append(String.localizedStringWithFormat(cpuFormat, cpu))
        }
        if memoryMB > 0 {
            let memFormat = String(
                localized: "mobile.agentChat.machineCard.specMemory",
                defaultValue: "%@ GB",
                bundle: .module
            )
            let memValue = AgentMachineResources.formatDecimal(Double(memoryMB) / 1024.0)
            parts.append(String.localizedStringWithFormat(memFormat, memValue))
        }
        if diskMB > 0 {
            let diskFormat = String(
                localized: "mobile.agentChat.machineCard.specDisk",
                defaultValue: "%@ GB disk",
                bundle: .module
            )
            let diskValue = AgentMachineResources.formatDecimal(Double(diskMB) / 1024.0)
            parts.append(String.localizedStringWithFormat(diskFormat, diskValue))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// Lifecycle state of a Cloud machine from `cloud.machine.list` / `cloud.machine.get`.
public enum AgentCloudMachineStatus: String, Hashable, Sendable, Codable {
    case provisioning
    case starting
    case running
    case pausing
    case paused
    case deleting
    case failed
}

/// Snapshot of a Cloud machine for the composer machine chip & Cloud card.
public struct AgentCloudMachineInfo: Hashable, Sendable, Codable {
    public var id: String
    public var teamID: String?
    public var name: String
    public var status: AgentCloudMachineStatus
    public var size: AgentCloudMachineSpec?
    public var error: String?
    public var pauseReason: String?
    public var pausedBySpendCap: Bool

    public init(
        id: String,
        teamID: String? = nil,
        name: String,
        status: AgentCloudMachineStatus,
        size: AgentCloudMachineSpec? = nil,
        error: String? = nil,
        pauseReason: String? = nil,
        pausedBySpendCap: Bool = false
    ) {
        self.id = id
        self.teamID = teamID
        self.name = name
        self.status = status
        self.size = size
        self.error = error
        self.pauseReason = pauseReason
        self.pausedBySpendCap = pausedBySpendCap
    }
}

/// Cached host health reading reported by acpmux (`_acpmux/status` `peers[].health`).
public struct AgentMachineResources: Hashable, Sendable, Codable {
    public static let binaryGiB: Double = 1_073_741_824

    public var ramFreeBytes: Double?
    public var ramTotalBytes: Double?
    public var diskFreeBytes: Double?
    public var diskTotalBytes: Double?
    public var load1: Double?
    public var cores: Int?

    public init(
        ramFreeBytes: Double? = nil,
        ramTotalBytes: Double? = nil,
        diskFreeBytes: Double? = nil,
        diskTotalBytes: Double? = nil,
        load1: Double? = nil,
        cores: Int? = nil
    ) {
        self.ramFreeBytes = ramFreeBytes
        self.ramTotalBytes = ramTotalBytes
        self.diskFreeBytes = diskFreeBytes
        self.diskTotalBytes = diskTotalBytes
        self.load1 = load1
        self.cores = cores
    }

    /// Convenience initializer matching Mac `machineCardModel` / `machineResources` decimal-GB inputs (`bytes / 1e9`).
    public init(
        ramFreeGB: Double? = nil,
        ramTotalGB: Double? = nil,
        diskFreeGB: Double? = nil,
        diskTotalGB: Double? = nil,
        load1: Double? = nil,
        cores: Int? = nil
    ) {
        self.init(
            ramFreeBytes: ramFreeGB.map { $0 * 1_000_000_000 },
            ramTotalBytes: ramTotalGB.map { $0 * 1_000_000_000 },
            diskFreeBytes: diskFreeGB.map { $0 * 1_000_000_000 },
            diskTotalBytes: diskTotalGB.map { $0 * 1_000_000_000 },
            load1: load1.map(Self.round1),
            cores: cores
        )
    }

    /// Parses acpmux `_acpmux/status` `peers[].health` (`unsupported` returns nil).
    /// Absent fields remain nil so the card omits unreadable meters rather than fabricating zeros.
    public init?(healthJSON: JSONValue) {
        guard healthJSON["unsupported"] != .bool(true) else { return nil }

        let ram = healthJSON["ram"]
        let rawRamFree = ram?["freeBytes"]?.numberValue
        let parsedRamFree = rawRamFree.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        let rawRamTotal = ram?["totalBytes"]?.numberValue
        let parsedRamTotal = rawRamTotal.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }

        let disk = healthJSON["disk"]
        let rawDiskFree = disk?["freeBytes"]?.numberValue
        let parsedDiskFree = rawDiskFree.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        let rawDiskTotal = disk?["totalBytes"]?.numberValue
        let parsedDiskTotal = rawDiskTotal.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }

        let rawLoad = healthJSON["load"]?.arrayValue?.first?.numberValue
        let parsedLoad = rawLoad.flatMap { $0.isFinite && $0 >= 0 ? Self.round1($0) : nil }
        let rawCores = healthJSON["pressure"]?["cores"]?.numberValue ?? healthJSON["cpus"]?.numberValue
        let parsedCores = rawCores.flatMap { value -> Int? in
            guard value.isFinite && value >= 1 else { return nil }
            return Int(value.rounded())
        }

        let hasLoad = parsedLoad != nil && (parsedCores ?? 0) > 0
        guard parsedRamFree != nil || parsedDiskFree != nil || hasLoad else { return nil }

        self.init(
            ramFreeBytes: parsedRamFree,
            ramTotalBytes: parsedRamTotal,
            diskFreeBytes: parsedDiskFree,
            diskTotalBytes: parsedDiskTotal,
            load1: parsedLoad,
            cores: parsedCores
        )
    }

    static func round1(_ value: Double) -> Double {
        (value * 10).rounded() / 10
    }

    static func clamp01(_ value: Double) -> Double {
        min(1, max(0, value))
    }

    /// Formats one decimal place with trailing `.0` trimmed (matching Mac `formatNumber`).
    public static func formatDecimal(_ value: Double) -> String {
        let rounded = round1(value)
        if rounded == rounded.rounded(.towardZero) && rounded.isFinite && rounded >= Double(Int.min) && rounded <= Double(Int.max) {
            return "\(Int(rounded))"
        }
        return String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), rounded)
    }
}

/// Steady dot tone on the chip. `.none` is used when `.ready` (no green dot on the composer chip).
public enum MachineChipDotTone: String, Hashable, Sendable {
    case none
    case warning
    case muted
    case danger
}

/// Chip readiness/transition state matching Mac `machineChipModel.ts`.
public enum MachineChipState: String, Hashable, Sendable, Codable {
    case ready
    case reconnecting
    case starting
    case syncing
    case moving
    case capturing
    case restoring
    case waking
    case paused
    case deleting
    case partial
    case failed
    case machineFailed

    public var dot: MachineChipDotTone {
        switch self {
        case .ready: .none
        case .reconnecting, .starting, .syncing, .moving, .capturing, .restoring, .waking: .warning
        case .paused, .deleting: .muted
        case .partial, .failed, .machineFailed: .danger
        }
    }

    public var stateWord: String? {
        switch self {
        case .ready, .deleting:
            nil
        case .reconnecting:
            String(localized: "mobile.agentChat.machineChip.state.reconnecting", defaultValue: "Reconnecting", bundle: .module)
        case .starting:
            String(localized: "mobile.agentChat.machineChip.state.settingUp", defaultValue: "Setting up", bundle: .module)
        case .syncing:
            String(localized: "mobile.agentChat.machineChip.state.copying", defaultValue: "Copying files", bundle: .module)
        case .moving:
            String(localized: "mobile.agentChat.machineChip.state.switching", defaultValue: "Moving", bundle: .module)
        case .capturing:
            String(localized: "mobile.agentChat.machineChip.state.capturing", defaultValue: "Capturing", bundle: .module)
        case .restoring:
            String(localized: "mobile.agentChat.machineChip.state.restoring", defaultValue: "Restoring", bundle: .module)
        case .waking:
            String(localized: "mobile.agentChat.machineCard.waking", defaultValue: "Waking", bundle: .module)
        case .paused:
            String(localized: "mobile.agentChat.machineCard.asleep", defaultValue: "Asleep", bundle: .module)
        case .partial:
            String(localized: "mobile.agentChat.machineChip.state.partial", defaultValue: "Partly copied", bundle: .module)
        case .failed:
            String(localized: "mobile.agentChat.machineChip.state.failed", defaultValue: "Move failed", bundle: .module)
        case .machineFailed:
            String(localized: "mobile.agentChat.machineCard.failed", defaultValue: "Failed", bundle: .module)
        }
    }

    public var isAsleepOrDown: Bool {
        self == .paused || self == .deleting || self == .machineFailed
    }
}

/// Returns true for opaque UUIDs or hex machine IDs (e.g. `"0195f..."` or `"vm-a1b2c3d4e5f6"`).
/// Mac `machineCardText.ts`: raw IDs never render directly in the chip or card title.
public func isRawMachineID(_ value: String) -> Bool {
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return true }
    if UUID(uuidString: trimmed) != nil { return true }
    let pattern = #"^(?:[a-z]+[-_])?[0-9a-f]{12,}$"#
    return trimmed.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
}

/// Picks a clean human label for the machine, hiding raw UUID/hex IDs.
public func shownMachineName(_ value: String?) -> String? {
    guard let raw = value?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
    return isRawMachineID(raw) ? nil : raw
}

/// Live machine metadata owned by `AgentChatStore` for a started chat.
public struct AgentChatMachineState: Hashable, Sendable, Codable {
    public var kind: AgentChatMachineKind
    public var id: String?
    public var name: String?
    public var localName: String?
    public var connected: Bool?
    public var chipState: MachineChipState
    public var cloudMachine: AgentCloudMachineInfo?
    public var resources: AgentMachineResources?
    public var isWaking: Bool
    public var wakeError: String?

    public init(
        kind: AgentChatMachineKind,
        id: String? = nil,
        name: String? = nil,
        localName: String? = nil,
        connected: Bool? = nil,
        chipState: MachineChipState = .ready,
        cloudMachine: AgentCloudMachineInfo? = nil,
        resources: AgentMachineResources? = nil,
        isWaking: Bool = false,
        wakeError: String? = nil
    ) {
        self.kind = kind
        self.id = id
        self.name = name
        self.localName = localName
        self.connected = connected
        self.chipState = chipState
        self.cloudMachine = cloudMachine
        self.resources = resources
        self.isWaking = isWaking
        self.wakeError = wakeError
    }

    /// Combines the base chip state with live `CloudMachine` stage and link offline status.
    public func resolvedChipState(isOffline: Bool = false) -> MachineChipState {
        if kind == .cloud {
            if isWaking { return .waking }
            if let status = cloudMachine?.status {
                switch status {
                case .provisioning, .starting:
                    return .waking
                case .pausing, .paused:
                    return .paused
                case .deleting:
                    return .deleting
                case .failed:
                    return .machineFailed
                case .running:
                    break
                }
            }
        }
        if chipState != .ready { return chipState }
        if isOffline || connected == false { return .reconnecting }
        return .ready
    }

    public var displayName: String {
        switch kind {
        case .cloud:
            if let friendly = shownMachineName(cloudMachine?.name) { return friendly }
            if let friendly = shownMachineName(name) { return friendly }
            if let cpu = cloudMachine?.size?.cpu, cpu > 0 {
                let cpuFormat = String(
                    localized: "mobile.agentChat.machineCard.cloudCpuFallback",
                    defaultValue: "Cloud · %lld vCPU",
                    bundle: .module
                )
                return String.localizedStringWithFormat(cpuFormat, cpu)
            }
            return String(localized: "mobile.agentChat.machineChip.cloud", defaultValue: "Cloud", bundle: .module)
        case .local:
            return shownMachineName(name)
                ?? shownMachineName(localName)
                ?? String(localized: "mobile.agentChat.machineChip.thisMac", defaultValue: "This Mac", bundle: .module)
        case .ssh:
            return shownMachineName(name)
                ?? shownMachineName(cloudMachine?.name)
                ?? String(localized: "mobile.agentChat.machineChip.remote", defaultValue: "Remote", bundle: .module)
        }
    }

    /// Accessibility label matching Mac `machineChip.label` / `machineChip.labelState`.
    public func accessibilityLabel(isOffline: Bool = false) -> String {
        let machineName = displayName
        let resolved = resolvedChipState(isOffline: isOffline)
        if let word = resolved.stateWord {
            let format = String(
                localized: "mobile.agentChat.machineChip.labelState",
                defaultValue: "Machine: %@, %@",
                bundle: .module
            )
            return String.localizedStringWithFormat(format, machineName, word)
        }
        let format = String(
            localized: "mobile.agentChat.machineChip.label",
            defaultValue: "Machine: %@",
            bundle: .module
        )
        return String.localizedStringWithFormat(format, machineName)
    }

    public func cardModel(isOffline: Bool = false) -> CloudMachineCardModel {
        CloudMachineCardModel.build(from: self, isOffline: isOffline)
    }
}

public enum CloudMachineCardStatus: String, Hashable, Sendable {
    case awake
    case asleep
    case waking
    case failed
    case reconnecting

    public var label: String {
        switch self {
        case .awake:
            String(localized: "mobile.agentChat.machineCard.awake", defaultValue: "Awake", bundle: .module)
        case .asleep:
            String(localized: "mobile.agentChat.machineCard.asleep", defaultValue: "Asleep", bundle: .module)
        case .waking:
            String(localized: "mobile.agentChat.machineCard.waking", defaultValue: "Waking", bundle: .module)
        case .failed:
            String(localized: "mobile.agentChat.machineCard.failed", defaultValue: "Failed", bundle: .module)
        case .reconnecting:
            String(localized: "mobile.agentChat.machineChip.state.reconnecting", defaultValue: "Reconnecting", bundle: .module)
        }
    }
}

public struct CloudMachineLoadReading: Hashable, Sendable {
    public var load: Double
    public var cores: Int
    public var fraction: Double

    public var formattedValue: String {
        let format = String(
            localized: "mobile.agentChat.machineCard.loadValue",
            defaultValue: "%@/%lld cores busy",
            bundle: .module
        )
        return String.localizedStringWithFormat(format, AgentMachineResources.formatDecimal(load), cores)
    }
}

public struct CloudMachineMemoryReading: Hashable, Sendable {
    public var freeGB: Double
    public var usedGB: Double?
    public var totalGB: Double?
    public var fraction: Double?

    public var formattedValue: String {
        if let usedGB, let totalGB {
            let format = String(
                localized: "mobile.agentChat.machineCard.usedOf",
                defaultValue: "%@ of %@ GB",
                bundle: .module
            )
            return String.localizedStringWithFormat(
                format,
                AgentMachineResources.formatDecimal(usedGB),
                AgentMachineResources.formatDecimal(totalGB)
            )
        }
        let format = String(
            localized: "mobile.agentChat.machineCard.memoryFree",
            defaultValue: "%@ GB free",
            bundle: .module
        )
        return String.localizedStringWithFormat(format, AgentMachineResources.formatDecimal(freeGB))
    }
}

public struct CloudMachineDiskReading: Hashable, Sendable {
    public var usedGB: Double
    public var totalGB: Double
    public var fraction: Double

    public var formattedValue: String {
        let format = String(
            localized: "mobile.agentChat.machineCard.usedOf",
            defaultValue: "%@ of %@ GB",
            bundle: .module
        )
        return String.localizedStringWithFormat(
            format,
            AgentMachineResources.formatDecimal(usedGB),
            AgentMachineResources.formatDecimal(totalGB)
        )
    }
}

public enum CloudMachineCardUsage: Hashable, Sendable {
    case readings(load: CloudMachineLoadReading?, memory: CloudMachineMemoryReading?, disk: CloudMachineDiskReading?)
    case unread
    case asleep
    case none
}

/// View model for the popover opened by tapping `ComposerMachineChip` (`#71655`, `#72473`, `#72483`).
public struct CloudMachineCardModel: Hashable, Sendable {
    public var name: String
    public var kind: AgentChatMachineKind
    public var specs: AgentCloudMachineSpec?
    public var status: CloudMachineCardStatus?
    public var usage: CloudMachineCardUsage
    public var canWake: Bool
    public var note: String?
    public var isNoteError: Bool

    public static func build(from machine: AgentChatMachineState, isOffline: Bool = false) -> CloudMachineCardModel {
        let resolved = machine.resolvedChipState(isOffline: isOffline)
        let specs = machine.cloudMachine?.size
        let isCloud = machine.kind == .cloud

        let cardStatus: CloudMachineCardStatus? = {
            if isCloud {
                if resolved == .waking || resolved == .starting { return .waking }
                if resolved == .paused || resolved == .deleting { return .asleep }
                if resolved == .machineFailed || resolved == .failed { return .failed }
                if isOffline || machine.connected == false || resolved == .reconnecting { return .reconnecting }
                if machine.cloudMachine?.status == .running || machine.connected == true || machine.resources != nil {
                    return .awake
                }
                return nil
            } else {
                if resolved == .reconnecting || isOffline || machine.connected == false { return .reconnecting }
                if resolved == .machineFailed || resolved == .failed { return .failed }
                return nil
            }
        }()

        // Never show stale pre-sleep meters or treat a down/sleeping machine as having live readings.
        let allowReadings = !resolved.isAsleepOrDown && resolved != .reconnecting && !isOffline && machine.connected != false
            && (isCloud ? cardStatus == .awake : true)

        let usage: CloudMachineCardUsage = {
            guard allowReadings else { return isCloud ? .asleep : .none }
            guard let resources = machine.resources else { return isCloud ? .unread : .none }
            let loadRow = buildLoad(resources)
            let memoryRow = buildMemory(resources, specs: specs)
            let diskRow = buildDisk(resources, specs: specs)
            if loadRow == nil && memoryRow == nil && diskRow == nil {
                return isCloud ? .unread : .none
            }
            return .readings(load: loadRow, memory: memoryRow, disk: diskRow)
        }()

        let hasCloudID = (machine.cloudMachine?.id.isEmpty == false) || (machine.id?.isEmpty == false)
        let canWake = isCloud && cardStatus == .asleep && hasCloudID

        var note: String?
        var isNoteError = false
        if let wakeError = machine.wakeError, !wakeError.isEmpty {
            note = wakeError
            isNoteError = true
        } else if cardStatus == .failed, let error = machine.cloudMachine?.error, !error.isEmpty {
            note = error
            isNoteError = true
        } else if cardStatus == .asleep, machine.cloudMachine?.pausedBySpendCap == true {
            note = String(
                localized: "mobile.agentChat.machineCard.pausedBySpendCap",
                defaultValue: "Paused at spend cap",
                bundle: .module
            )
        } else if !isCloud && allowReadings && usage == .none {
            note = isOffline
                ? nil
                : (machine.kind == .local
                    ? String(localized: "mobile.agentChat.machineCard.runsLocal", defaultValue: "Runs on this Mac", bundle: .module)
                    : String(localized: "mobile.agentChat.machineCard.runsRemote", defaultValue: "Remote host", bundle: .module))
        }

        return CloudMachineCardModel(
            name: machine.displayName,
            kind: machine.kind,
            specs: specs,
            status: cardStatus,
            usage: usage,
            canWake: canWake,
            note: note,
            isNoteError: isNoteError
        )
    }

    private static func buildLoad(_ resources: AgentMachineResources) -> CloudMachineLoadReading? {
        guard let load = resources.load1, let cores = resources.cores, cores > 0 else { return nil }
        return CloudMachineLoadReading(
            load: load,
            cores: cores,
            fraction: AgentMachineResources.clamp01(load / Double(cores))
        )
    }

    private static func buildMemory(_ resources: AgentMachineResources, specs: AgentCloudMachineSpec?) -> CloudMachineMemoryReading? {
        guard let ramFreeBytes = resources.ramFreeBytes, ramFreeBytes >= 0 else { return nil }
        let freeGB = AgentMachineResources.round1(ramFreeBytes / AgentMachineResources.binaryGiB)
        let totalRawGB: Double? = if let specMemoryMB = specs?.memoryMB, specMemoryMB > 0 {
            Double(specMemoryMB) / 1024.0
        } else if let ramTotalBytes = resources.ramTotalBytes, ramTotalBytes > 0 {
            ramTotalBytes / AgentMachineResources.binaryGiB
        } else {
            nil
        }

        guard let totalRawGB, totalRawGB > 0 else {
            return CloudMachineMemoryReading(freeGB: freeGB, usedGB: nil, totalGB: nil, fraction: nil)
        }
        let roundedTotal = AgentMachineResources.round1(totalRawGB)
        let clampedFree = min(freeGB, roundedTotal)
        let usedGB = AgentMachineResources.round1(max(0, roundedTotal - clampedFree))
        return CloudMachineMemoryReading(
            freeGB: clampedFree,
            usedGB: usedGB,
            totalGB: roundedTotal,
            fraction: AgentMachineResources.clamp01(1 - freeGB / totalRawGB)
        )
    }

    private static func buildDisk(_ resources: AgentMachineResources, specs: AgentCloudMachineSpec?) -> CloudMachineDiskReading? {
        guard let diskFreeBytes = resources.diskFreeBytes, diskFreeBytes >= 0 else { return nil }
        let diskTotalRawGB: Double? = if let diskTotalBytes = resources.diskTotalBytes, diskTotalBytes > 0 {
            diskTotalBytes / AgentMachineResources.binaryGiB
        } else if let specDiskMB = specs?.diskMB, specDiskMB > 0 {
            Double(specDiskMB) / 1024.0
        } else {
            nil
        }
        guard let diskTotalRawGB, diskTotalRawGB > 0 else { return nil }
        let diskFreeGB = AgentMachineResources.round1(diskFreeBytes / AgentMachineResources.binaryGiB)
        let diskTotalGB = AgentMachineResources.round1(diskTotalRawGB)
        let clampedFree = min(diskFreeGB, diskTotalGB)
        let usedGB = AgentMachineResources.round1(max(0, diskTotalGB - clampedFree))
        return CloudMachineDiskReading(
            usedGB: usedGB,
            totalGB: diskTotalGB,
            fraction: AgentMachineResources.clamp01(1 - diskFreeGB / diskTotalRawGB)
        )
    }
}
