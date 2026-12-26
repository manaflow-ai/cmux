import Foundation

/// The New Machine dialog's choices, and what they allow, as classic cmux's sheet had them.
nonisolated struct ClassicCloudMachineForm: Equatable, Sendable {
    nonisolated enum Catalog: Equatable, Sendable { case loading, loaded(ClassicCloudNetworkCatalog), failed }

    var name = ""
    /// The machine to fork; nil: the default image.
    var source: ClassicCloudCreateRequest.Source?
    /// Nil until the plan's sizes are known, or when Classic names none: its own default.
    private(set) var memoryMb: Int?
    var network = ClassicCloudNetworkPolicy()
    var keepsAgentsUpdated = true
    private(set) var limits = ClassicCloudLimits()
    private(set) var machines: [ClassicCloudCreateRequest.Source] = []
    var catalog = Catalog.loading

    init(name: String = "", memoryMb: Int? = nil, keepsAgentsUpdated: Bool = true, limits: ClassicCloudLimits?, machines: [ClassicCloudCreateRequest.Source]) {
        (self.name, self.keepsAgentsUpdated) = (name, keepsAgentsUpdated)
        update(limits: limits, machines: machines)
        if let memoryMb { pick(memoryMb: memoryMb) }
    }

    /// Newer limits or machines keep the choices they still allow.
    mutating func update(limits next: ClassicCloudLimits?, machines: [ClassicCloudCreateRequest.Source]) {
        if let next { limits = next }
        self.machines = machines
        if let source, !machines.contains(source) { self.source = nil }
        if memoryMb.map({ !sizes.contains($0) }) ?? true { memoryMb = sizes.contains(8192) ? 8192 : sizes.first }
    }

    var sizes: [Int] {
        let locked = Set(limits.lockedMemoryOptionsMb ?? [])
        return Set(limits.memoryOptionsMb ?? []).filter { ClassicCloudLimits.diskGB(memoryMb: $0) != nil && !locked.contains($0) }.sorted()
    }

    /// Sizes a larger plan sells: listed with their plan, never picked.
    var lockedSizes: [Int] { Set(limits.lockedMemoryOptionsMb ?? []).filter { ClassicCloudLimits.diskGB(memoryMb: $0) != nil }.sorted() }

    /// Picks a size the plan includes; false for any other.
    @discardableResult
    mutating func pick(memoryMb size: Int) -> Bool {
        guard sizes.contains(size) else { return false }
        memoryMb = size
        return true
    }

    var isFork: Bool { source != nil }

    /// Classic names sizes and the plan includes none of them.
    var hasNoSize: Bool { !isFork && sizes.isEmpty && !lockedSizes.isEmpty }

    var canCreate: Bool { !hasNoSize }

    /// The plan the locked sizes need.
    var upgradePlan: String? { lockedSizes.compactMap { limits.upgradePlan(memoryMb: $0) }.last }

    /// A size's row for the menu: a locked one names the plan it needs.
    func title(memoryMb: Int) -> String {
        let title = limits.sizeTitle(memoryMb: memoryMb)
        guard lockedSizes.contains(memoryMb), let plan = limits.upgradePlan(memoryMb: memoryMb) else { return title }
        return ClassicCloudStrings.requires(title, plan: plan.capitalized)
    }

    /// The line under the choices, and whether it warns.
    var note: (text: String, warns: Bool)? {
        if isFork { return (ClassicCloudStrings.forkInherits, false) }
        if hasNoSize { return (ClassicCloudStrings.noSize, true) }
        if let memoryMb, !limits.poolFits(vcpus: limits.vcpus(memoryMb: memoryMb), memoryMb: memoryMb) { return (ClassicCloudStrings.poolShortfall, true) }
        if case .failed = catalog { return (ClassicCloudStrings.networkUnavailable, true) }
        if keepsAgentsUpdated, case .loaded(let catalog) = catalog, catalog.blocksAgentUpdates(network) { return (ClassicCloudStrings.networkBlocksAgents, true) }
        return limits.poolText.map { ($0, false) }
    }

    var request: ClassicCloudCreateRequest {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var request = ClassicCloudCreateRequest(name: name.isEmpty ? nil : name)
        if let source {
            request.source = source
        } else {
            request.memoryMb = memoryMb
            if case .loaded = catalog { request.network = network }
            request.keepsAgentsUpdated = keepsAgentsUpdated
        }
        return request
    }
}
