public import Foundation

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
