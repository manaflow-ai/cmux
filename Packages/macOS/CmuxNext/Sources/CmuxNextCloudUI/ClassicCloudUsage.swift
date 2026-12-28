public import Foundation

/// What the agents of each machine used over the last days, at their API's prices.
public nonisolated struct ClassicCloudUsage: Decodable, Equatable, Sendable {
    public nonisolated struct Machine: Decodable, Equatable, Sendable {
        public var id: String
        public var totalTokens, apiEquivalentUsd: Double
    }

    public var periodDays: Int
    public var machines: [Machine]

    /// "$1.23 · 41K tokens · 30d" by machine, a measured zero included; none for a machine classic has no reading of. Made once
    /// per reading, never as the pane's rows are.
    var lines: [String: String] {
        Dictionary(machines.map {
            ($0.id, ClassicCloudStrings.usage(cost: $0.apiEquivalentUsd.formatted(.currency(code: "USD").presentation(.narrow)),
                                              tokens: $0.totalTokens.formatted(.number.notation(.compactName).precision(.fractionLength(0...1))), days: periodDays))
        }, uniquingKeysWith: { first, _ in first })
    }
}
