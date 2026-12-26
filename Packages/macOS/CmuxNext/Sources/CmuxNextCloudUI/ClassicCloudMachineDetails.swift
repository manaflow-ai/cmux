public import Foundation

/// What Classic says of a machine beyond its row: what its menu can offer, its address and its size.
public nonisolated struct ClassicCloudMachineDetails: Decodable, Equatable, Sendable {
    /// The verbs the machine's provider honors.
    public nonisolated struct Capabilities: Decodable, Equatable, Sendable {
        public var snapshot, restore, fork, restart, sizing: Bool?
    }

    public nonisolated struct Address: Decodable, Equatable, Sendable { public var ipv4, ipv6: String? }

    public nonisolated struct Shape: Decodable, Equatable, Sendable { public var vcpus, memoryMb, diskMb: Int? }

    /// Who made the machine, as their team knows them.
    public nonisolated struct Creator: Decodable, Equatable, Sendable { public var displayName: String? }

    public var kind: String?
    public var image: String?
    public var createdBy: Creator?
    /// Milliseconds since 1970.
    public var createdAt: Double?
    public var address: Address?
    public var capabilities: Capabilities?
    /// `latest` keeps the machine's coding agents up to date, `image` keeps the image's; nil: an older server.
    public var agentUpdates: String?
    public var resources, resourceReservation: Shape?

    public init(kind: String? = nil, address: Address? = nil, capabilities: Capabilities? = nil, agentUpdates: String? = nil, resources: Shape? = nil) {
        (self.kind, self.address, self.capabilities, self.agentUpdates, self.resources) = (kind, address, capabilities, agentUpdates, resources)
    }

    // A server too old to name a verb supports it; restart alone must be named (classic `VMCapabilities`).
    var canCheckpoint: Bool { capabilities?.snapshot ?? true }
    var canResize: Bool { capabilities?.sizing ?? true }
    var canRestart: Bool { capabilities?.restart ?? false }
    /// Without a fork of the provider's own, Classic makes one from a snapshot.
    var canFork: Bool { capabilities?.fork ?? true || canCheckpoint && capabilities?.restore ?? true }

    /// "vm_1 · Desktop · by Ada · 3 hr. ago": the machine's id, what it is, who made it and when.
    func facts(id: String) -> String {
        let creator = createdBy?.displayName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let age = createdAt.flatMap { $0 > 0 ? Date(timeIntervalSince1970: $0 / 1000) : nil }
        return [id, isDesktop ? ClassicCloudStrings.kindDesktop : ClassicCloudStrings.kindTerminal, creator.isEmpty ? nil : ClassicCloudStrings.createdBy(creator),
                age?.formatted(.relative(presentation: .named, unitsStyle: .abbreviated))].compactMap(\.self).joined(separator: " · ")
    }

    var isDesktop: Bool { kind == "desktop" }
    var privateAddress: String? { address?.ipv4 ?? address?.ipv6 }
    /// The machine's measured size, else what its plan's pool counts it as.
    var size: Shape? { resourceReservation ?? resources }
}

/// The plan's limits as Classic lists them (`GET /api/vm` `limits`): sizes, resize ceilings, machines and the shared pool.
public nonisolated struct ClassicCloudLimits: Decodable, Equatable, Sendable {
    public var planId: String?
    public var savedVmCount, savedVmLimit: Int?
    public var poolVcpus, poolMemoryMb, usedVcpus, usedMemoryMb: Int?
    public var memoryOptionsMb, lockedMemoryOptionsMb: [Int]?
    public var memoryUpgradePlanId: String?
    public var memoryUpgradePlansByMb: [String: String]?
    public var vcpusByMemoryMb: [String: Int]?
    public var maxDiskMb, maxMemoryMb, maxVcpus: Int?

    public init() {}

    /// The disk (GB) that comes with a memory size; nil for a size Classic does not sell.
    static func diskGB(memoryMb: Int) -> Int? {
        [4096: 16, 8192: 32, 16384: 64, 24576: 96, 32768: 128, 65536: 128][memoryMb]
    }

    func vcpus(memoryMb: Int) -> Int { vcpusByMemoryMb?[String(memoryMb)] ?? max(2, memoryMb / 2048) }

    /// "4 vCPU · 8 GB RAM · 32 GB disk".
    func sizeTitle(memoryMb: Int) -> String {
        ClassicCloudStrings.sizeTitle(vcpus: vcpus(memoryMb: memoryMb), memoryGB: memoryMb / 1024, diskGB: Self.diskGB(memoryMb: memoryMb) ?? 0)
    }

    /// The plan that sells a locked size; nil when none does.
    func upgradePlan(memoryMb: Int) -> String? {
        memoryUpgradePlansByMb.map { $0[String(memoryMb)] } ?? memoryUpgradePlanId
    }

    /// "2/10", or "2" on a plan without a limit; nil when Classic did not say.
    var countText: String? {
        savedVmCount.map { count in savedVmLimit.map { "\(count)/\($0)" } ?? String(count) }
    }

    /// "2 of 10 machines in use"; nil when Classic did not say.
    var machinesText: String? {
        guard let count = savedVmCount else { return nil }
        guard let limit = savedVmLimit else { return ClassicCloudStrings.machinesInUse(count) }
        return ClassicCloudStrings.machinesInUse(count, of: limit)
    }

    /// "4 of 20 vCPUs · 8 of 40 GB RAM in use"; nil for a plan without a shared pool.
    var poolText: String? {
        guard let poolVcpus, let poolMemoryMb, let usedVcpus, let usedMemoryMb else { return nil }
        return ClassicCloudStrings.pool(usedVcpus: usedVcpus, vcpus: poolVcpus, usedGB: usedMemoryMb / 1024, memoryGB: poolMemoryMb / 1024)
    }

    /// Whether the pool has `vcpus` and `memoryMb` free, true for a plan without one. Classic enforces it.
    func poolFits(vcpus: Int, memoryMb: Int) -> Bool {
        guard let poolVcpus, let poolMemoryMb, let usedVcpus, let usedMemoryMb else { return true }
        return vcpus <= poolVcpus - usedVcpus && memoryMb <= poolMemoryMb - usedMemoryMb
    }
}

/// One step up of a machine's size, as its Resize menu offers them; a machine only grows.
nonisolated enum ClassicCloudResize: Equatable, Sendable {
    case cpu(Int), memoryGB(Int), diskGB(Int)

    static let cpus = [4, 8, 12, 16, 32].map(Self.cpu)
    static let memories = [8, 16, 24, 32, 64].map(Self.memoryGB)
    static let disks = [64, 128, 256].map(Self.diskGB)

    var title: String {
        switch self {
        case .cpu(let count): ClassicCloudStrings.increaseToCPUs(count)
        case .memoryGB(let size), .diskGB(let size): ClassicCloudStrings.increaseToGiB(size)
        }
    }

    /// The `resize` call's argument.
    var argument: (name: String, value: Int) {
        switch self {
        case .cpu(let count): ("cpu", count)
        case .memoryGB(let size): ("memory_mb", size * 1024)
        case .diskGB(let size): ("storage_mb", size * 1024)
        }
    }

    /// Whether it grows a machine of `size` within the plan. A running machine's growth comes out of the shared pool.
    func isAllowed(from size: ClassicCloudMachineDetails.Shape?, limits: ClassicCloudLimits, isRunning: Bool) -> Bool {
        let (current, ceiling): (Int?, Int?) = switch self {
        case .cpu: (size?.vcpus, limits.maxVcpus)
        case .memoryGB: (size?.memoryMb, limits.maxMemoryMb)
        case .diskGB: (size?.diskMb, limits.maxDiskMb)
        }
        let target = argument.value
        guard target > current ?? 0, ceiling.map({ target <= $0 }) ?? true else { return false }
        guard isRunning, let current else { return true }
        switch self {
        case .cpu: return limits.poolFits(vcpus: target - current, memoryMb: 0)
        case .memoryGB: return limits.poolFits(vcpus: 0, memoryMb: target - current)
        case .diskGB: return true
        }
    }
}

/// What the agents of each machine used over the last days, at their API's prices.
public nonisolated struct ClassicCloudUsage: Decodable, Equatable, Sendable {
    public nonisolated struct Machine: Decodable, Equatable, Sendable {
        public var id: String
        public var totalTokens, apiEquivalentUsd: Double
    }

    public var periodDays: Int
    public var machines: [Machine]

    /// "$1.23 · 41K tokens · 30d", a measured zero included; nil: classic has no reading of the machine.
    func text(_ id: String) -> String? {
        machines.first { $0.id == id }.map {
            ClassicCloudStrings.usage(cost: $0.apiEquivalentUsd.formatted(.currency(code: "USD").presentation(.narrow)),
                                      tokens: $0.totalTokens.formatted(.number.notation(.compactName).precision(.fractionLength(0...1))), days: periodDays)
        }
    }
}
