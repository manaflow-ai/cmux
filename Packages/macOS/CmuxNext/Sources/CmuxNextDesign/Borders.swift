public import AppKit
public import CmuxNextDesignTokens

/// `appearance.borders` in cmux.json: `default` draws the app's borders,
/// hairlines and separators; `none` removes every one of them.
public nonisolated enum BorderMode: String, Sendable, CaseIterable, Codable, TunableChoice {
    case `default`
    case none

    public var tunableTitle: String {
        switch self {
        case .default: "Default"
        case .none: "None"
        }
    }
}

/// The one switch every border, hairline and separator in the app goes
/// through (pane borders, the focus ring, divider lines, tab, strip,
/// sidebar and palette separators, panel and badge strokes). A value, so
/// the rule is tested without views; `Borders.current` is the live one.
/// The rule (which modes draw lines) is cmux-design-core's `tokens.settings_borders`.
public nonisolated struct Borders: Sendable, Equatable, Decodable {
    public private(set) var mode: BorderMode
    /// Whether lines draw at all.
    public private(set) var drawsLines: Bool

    public init(mode: BorderMode) {
        self = Borders.resolve(Request(mode: mode))
    }

    /// `tokens.settings_borders`: `override` wins over `mode`. A fallback draws lines (the default mode).
    static func resolve(_ request: Request) -> Borders {
        DesignCore.value("tokens.settings_borders", request, as: Borders.self,
                         else: Borders(uncheckedMode: request.override ?? request.mode, drawsLines: true))
    }

    private init(uncheckedMode mode: BorderMode, drawsLines: Bool) {
        self.mode = mode
        self.drawsLines = drawsLines
    }

    private enum CodingKeys: String, CodingKey { case mode, drawsLines }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(uncheckedMode: try container.decode(BorderMode.self, forKey: .mode),
                  drawsLines: try container.decode(Bool.self, forKey: .drawsLines))
    }

    struct Request: Encodable, Hashable, Sendable {
        var mode: BorderMode
        var override: BorderMode?
    }

    /// The width a border of `width` points draws with: 0 under `none`.
    public func width(_ width: CGFloat) -> CGFloat { drawsLines ? width : 0 }

    /// The color a separator or border of `color` draws with: clear under
    /// `none`, so a separator view keeps its space (spacing and alignment
    /// do not move) and draws nothing.
    public func color(_ color: NSColor) -> NSColor { drawsLines ? color : .clear }
}

/// The live switch: a Debug Settings override, else cmux.json. Reading it
/// in an observed scope tracks the setting.
extension Borders {
    public nonisolated static let tunable = Tunable<BorderMode>.choice(
        "appearance.borders", .shape, "Borders",
        help: "None removes every border, hairline and separator (overrides appearance.borders in cmux.json).",
        default: .default, code: "Borders.tunable")

    @MainActor public static var current: Borders {
        let settings = DesignSettings.shared
        return settings.tokenMemos.borders.value {
            settings.tokenMemos.core.value(
                "tokens.settings_borders", Request(mode: settings.borders, override: tunable.override), as: Borders.self,
                else: Borders(uncheckedMode: tunable.override ?? settings.borders, drawsLines: true))
        }
    }
    @MainActor public static var drawsLines: Bool { current.drawsLines }
    @MainActor public static func width(_ width: CGFloat) -> CGFloat { current.width(width) }
    @MainActor public static func color(_ color: NSColor) -> NSColor { current.color(color) }
}
