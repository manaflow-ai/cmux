public import CmuxNextDesignTokens
public import CmuxTheme

/// The group colour rules live in cmux-design-core (`tokens.group_*`, cmux-tui/crates/cmux-design-core/src/tokens/group);
/// the Swift group types are a thin view that asks them through ``DesignCore``. An op over a small closed set of
/// inputs (a token, a role, a glass choice) is resolved once into a `static let` table; the rest run per call.
///
/// One run of `tokens.NAME` on `request`. A failure (a CCmuxAppFFI pin without the op) stops debug builds and answers
/// `fallback`, the caller's neutral reply, in Release (``DesignCore/value(_:_:as:else:)``).
package nonisolated func runGroupOp<Request: Encodable, Reply: Decodable>(
    _ name: String, _ request: Request, else fallback: @autoclosure () -> Reply
) -> Reply {
    DesignCore.value("tokens.\(name)", request, as: Reply.self, else: fallback())
}

/// A colour on the wire: `{r, g, b, a}`.
package nonisolated struct WireColor: Codable, Hashable, Sendable {
    let r: Double
    let g: Double
    let b: Double
    let a: Double

    package init(_ rgb: ThemeRGB) {
        r = rgb.red
        g = rgb.green
        b = rgb.blue
        a = rgb.alpha
    }

    package var rgb: ThemeRGB { ThemeRGB(red: r, green: g, blue: b, alpha: a) }

    /// Mid grey: the fallback colour when an op does not answer.
    package static let neutral = WireColor(ThemeRGB(red: 0.5, green: 0.5, blue: 0.5, alpha: 1))
}

/// The slice of `ThemeTokens` the group rules read (Rust `GroupTheme`).
package nonisolated struct WireTheme: Encodable, Hashable, Sendable {
    let isDark: Bool
    let sidebarBackground: WireColor
    let textPrimary: WireColor
    let hoverFill: WireColor
    let pressedFill: WireColor
    let ansi: [WireColor]

    package init(_ tokens: ThemeTokens) {
        isDark = tokens.isDark
        sidebarBackground = WireColor(tokens.sidebarBackground)
        textPrimary = WireColor(tokens.textPrimary)
        hoverFill = WireColor(tokens.hoverFill)
        pressedFill = WireColor(tokens.pressedFill)
        ansi = tokens.ansi.map(WireColor.init)
    }
}

/// The desktop picture's colour and bands (Rust `Wallpaper`).
package nonisolated struct WireWallpaper: Encodable, Hashable, Sendable {
    let red: Double
    let green: Double
    let blue: Double
    let bands: [WireWallpaper]

    package init(_ tint: WallpaperTint) {
        red = tint.red
        green = tint.green
        blue = tint.blue
        bands = tint.bands.map(WireWallpaper.init)
    }
}

/// A group tint on the wire: `"none"`, `{"palette": "red"}` or `{"custom": {r, g, b, a}}`.
package nonisolated struct WireTint: Encodable, Hashable, Sendable {
    let tint: GroupTint

    package init(_ tint: GroupTint) { self.tint = tint }

    private enum Key: String, CodingKey { case palette, custom }

    package func encode(to encoder: any Encoder) throws {
        switch tint {
        case .none:
            var single = encoder.singleValueContainer()
            try single.encode(GroupTint.noneWire)
        case let .palette(token):
            var keyed = encoder.container(keyedBy: Key.self)
            try keyed.encode(token, forKey: .palette)
        case let .custom(rgb):
            var keyed = encoder.container(keyedBy: Key.self)
            try keyed.encode(WireColor(rgb), forKey: .custom)
        }
    }
}
