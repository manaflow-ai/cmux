public import CmuxTheme
public import CmuxNextDesignTokens

/// A group gradient's colors (`sidebar.groupGradient`, ``GroupGradient``): what the ``GroupPalette/gradient`` palette
/// draws a group in, from its place among the colored groups.
extension GroupGradient {
    /// The color at `place` (0 the first stop, 1 the last): OKLCH lightness and chroma straight between the two stops
    /// around it and the hue the short way round, so a blend keeps its chroma and never passes through grey or brown.
    /// Out of sRGB the chroma drops until it fits; the hue and lightness hold (`tokens.group_gradient_rgb`).
    nonisolated public func rgb(at place: Double) -> ThemeRGB {
        runGroupOp("group_gradient_rgb", PlaceRequest(gradient: rawValue, place: place), else: WireColor.neutral).rgb
    }

    /// Where the `index`th of `count` colored groups sits on the gradient: spread from the first stop to the last, so
    /// the list always runs the whole gradient; a lone group takes the first stop (`tokens.group_gradient_place`).
    nonisolated public static func place(_ index: Int, of count: Int) -> Double {
        runGroupOp("group_gradient_place", IndexRequest(index: index, count: count), else: 0.0)
    }

    private nonisolated struct PlaceRequest: Encodable, Hashable, Sendable {
        let gradient: String
        let place: Double
    }

    private nonisolated struct IndexRequest: Encodable, Hashable, Sendable {
        let index: Int
        let count: Int
    }
}
