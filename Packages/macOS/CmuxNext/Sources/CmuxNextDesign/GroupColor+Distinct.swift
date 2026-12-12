public import CmuxTheme

/// The color a new space or browser profile takes: the palette color that looks the most unlike the ones there are.
/// The rules are cmux-design-core's (`tokens.group_automatic_after`, `tokens.group_perceptual_distance`).
extension GroupColor {
    /// The color a new space or browser profile gets after `existing`: every palette color once before any repeats,
    /// each the one farthest by eye (OKLab, ``perceptualDistance(to:)``) from the colors this round already holds; at
    /// the start of a round, the farthest from the last profile's. Ties go to the earlier in ``paletteOrder``.
    /// A recolored profile counts with its new color; no color, or a token this build doesn't know, counts for none.
    /// Deterministic: the same colors always give the same answer.
    /// - Parameter existing: The profiles' color tokens, oldest first.
    /// - Returns: The new profile's color; never blue or grey.
    nonisolated public static func automatic(after existing: [String]) -> GroupColor {
        runGroupOp("group_automatic_after", ["existing": existing], else: GroupColor.purple)
    }

    /// How far apart two tokens look: the OKLab distance between their vibrant swatches, the smaller of the light and
    /// dark variants, so two colors far apart here read as different in both appearances.
    /// - Parameter other: The token to compare with.
    /// - Returns: The distance; 0 for the same token, about 0.3 for colors across the wheel.
    nonisolated public func perceptualDistance(to other: GroupColor) -> Double {
        Self.distances[DistanceRequest(color: self, other: other)] ?? 0
    }

    private nonisolated struct DistanceRequest: Encodable, Hashable, Sendable {
        let color: GroupColor
        let other: GroupColor
    }

    /// Every pair's distance, resolved once (0 when the op does not answer).
    private nonisolated static let distances: [DistanceRequest: Double] = Dictionary(uniqueKeysWithValues:
        allCases.flatMap { color in allCases.map { other in
            let request = DistanceRequest(color: color, other: other)
            return (request, runGroupOp("group_perceptual_distance", request, else: 0.0))
        } })
}
