/// The gradient a sidebar under the ``GroupPalette/gradient`` palette steps its groups through (`sidebar.groupGradient`).
/// Each is two or three OKLCH stops, blended in OKLCH so a mix keeps its chroma instead of going brown (Leo
/// 2026-11-07: "you want to make sure you do the thing where they don't become brown ... It maintains its vibrance").
public nonisolated enum GroupGradient: String, Hashable, Sendable, CaseIterable {
    /// Pink, orange, then yellow. The default.
    case sunset
    /// Purple, cyan, then green.
    case aurora
    /// Blue, teal, then sea green.
    case lagoon
    /// Purple into orange.
    case twoTone

    /// The stops, top of the sidebar first: OKLCH lightness (0...1), chroma and hue in degrees
    /// (`tokens.group_gradient_stops`; the values live in cmux-design-core).
    public var stops: [(lightness: Double, chroma: Double, hue: Double)] {
        (Self.stopTable[self] ?? []).map { ($0.lightness, $0.chroma, $0.hue) }
    }

    /// Every gradient's stops, resolved once.
    private nonisolated static let stopTable: [GroupGradient: [Stop]] = Dictionary(uniqueKeysWithValues: allCases.map {
        ($0, DesignCore.value("tokens.group_gradient_stops", ["gradient": $0.rawValue], as: [Stop].self, else: []))
    })

    private nonisolated struct Stop: Decodable, Sendable {
        let lightness: Double
        let chroma: Double
        let hue: Double
    }
}
