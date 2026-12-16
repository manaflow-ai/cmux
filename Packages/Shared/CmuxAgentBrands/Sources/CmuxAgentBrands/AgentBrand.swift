import Foundation
import os

/// A brand that has a mark in design/agent-icons, such as `.claude` or `.openai`.
/// Codex and ChatGPT share `.openai`; `AgentBrandCatalog.brand(for:)` maps any agent,
/// harness or provider id to its brand. With ``AgentBrandCatalog/officialMarks`` on, Claude Code
/// and Codex draw their own app marks (`.claudecode`, `.codex`) instead.
public struct AgentBrandID: RawRepresentable, Hashable, Sendable, CustomStringConvertible {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public var description: String { rawValue }
}

/// A packed 0xRRGGBB color for the dark theme and one for the light theme.
public struct AgentBrandTone: Hashable, Sendable {
    public let dark: UInt32
    public let light: UInt32
    public init(dark: UInt32, light: UInt32) {
        self.dark = dark
        self.light = light
    }
    public func rgb(dark isDark: Bool) -> UInt32 { isDark ? dark : light }
}

public struct AgentBrandRect: Hashable, Sendable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double
    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

/// One path of a mark. `d` holds only absolute M, L, C and Z commands.
public struct AgentBrandPathSpec: Hashable, Sendable {
    public let d: String
    public let evenOdd: Bool
    /// This path's own brand color; nil uses the mark's tone.
    public let tone: AgentBrandTone?
    /// Opacity in the mono style; 0 hides detail that only the brand style paints.
    public let monoOpacity: Double
    /// Stroke at this width (view-box units) instead of filling.
    public let strokeWidth: Double?
    public init(d: String, evenOdd: Bool = false, tone: AgentBrandTone? = nil, monoOpacity: Double = 1, strokeWidth: Double? = nil) {
        self.d = d
        self.evenOdd = evenOdd
        self.tone = tone
        self.monoOpacity = monoOpacity
        self.strokeWidth = strokeWidth
    }
}

/// The brand style's rounded tile behind a mark (Kiro, Rovo Dev), in its own view box.
public struct AgentBrandTile: Hashable, Sendable {
    public let viewBox: AgentBrandRect
    public let radius: Double
    public let tone: AgentBrandTone
    public init(viewBox: AgentBrandRect, radius: Double, tone: AgentBrandTone) {
        self.viewBox = viewBox
        self.radius = radius
        self.tone = tone
    }
}

public struct AgentBrandGradientStop: Hashable, Sendable {
    public let offset: Double
    public let color: UInt32
    public let opacity: Double
    public init(offset: Double, color: UInt32, opacity: Double) {
        self.offset = offset
        self.color = color
        self.opacity = opacity
    }
}

/// A linear gradient the brand style lays over the whole mark (Gemini's highlights).
public struct AgentBrandGradient: Hashable, Sendable {
    public let x1: Double
    public let y1: Double
    public let x2: Double
    public let y2: Double
    public let stops: [AgentBrandGradientStop]
    public init(x1: Double, y1: Double, x2: Double, y2: Double, stops: [AgentBrandGradientStop]) {
        self.x1 = x1
        self.y1 = y1
        self.x2 = x2
        self.y2 = y2
        self.stops = stops
    }
}

/// Simpler art a brand draws at `AgentBrandCatalog.smallPointSize` or smaller, painted in the
/// mark's tone (Hermes Agent's wing in place of its traced portrait).
public struct AgentBrandArt: Hashable, Sendable {
    public let viewBox: AgentBrandRect
    public let paths: [AgentBrandPathSpec]
    public init(viewBox: AgentBrandRect, paths: [AgentBrandPathSpec]) {
        self.viewBox = viewBox
        self.paths = paths
    }
}

/// A brand's mark: geometry in `viewBox`, the brand colors, and its optional tile and overlays.
public struct AgentBrandSpec: Hashable, Sendable {
    public let name: String
    /// The owner publishes only a wordmark (Amp), so the mark is wider than tall.
    public let isWordmark: Bool
    public let viewBox: AgentBrandRect
    public let tone: AgentBrandTone
    public let paths: [AgentBrandPathSpec]
    /// Simpler art for small sizes; nil when the mark itself reads at 16 pt.
    public let small: AgentBrandArt?
    public let tile: AgentBrandTile?
    public let overlays: [AgentBrandGradient]

    /// The mark to draw at `pointSize`: the `small` art at `AgentBrandCatalog.smallPointSize`
    /// or below (without overlays, which belong to the full mark), else the mark itself.
    public func variant(forPointSize pointSize: Double) -> AgentBrandSpec {
        guard let small, pointSize <= AgentBrandCatalog.smallPointSize else { return self }
        return AgentBrandSpec(name: name, isWordmark: isWordmark, viewBox: small.viewBox, tone: tone,
                              paths: small.paths, small: nil, tile: tile, overlays: [])
    }
}

/// An agent or harness cmux supports.
public struct AgentDescriptor: Hashable, Sendable {
    public let id: String
    public let name: String
    /// nil when the agent publishes no mark; it draws the generic agent glyph.
    public let brand: AgentBrandID?
    /// The agent's own app mark, drawn instead of `brand` while ``AgentBrandCatalog/officialMarks``
    /// is on (Claude Code's mascot, the Codex mark); nil when it has none.
    public let officialBrand: AgentBrandID?
    public init(id: String, name: String, brand: AgentBrandID?, officialBrand: AgentBrandID? = nil) {
        self.id = id
        self.name = name
        self.brand = brand
        self.officialBrand = officialBrand
    }
}

/// How a mark is painted.
public enum AgentBrandStyle: Hashable, Sendable {
    /// The owner's colors (and tile, if any), chosen for the surface's lightness.
    case brand
    /// One color for every path: a template image tinted by its surroundings.
    case mono
}

public struct AgentBrandCatalog {
    public init() {}
    /// The mark for a brand.
    public static func spec(for brand: AgentBrandID) -> AgentBrandSpec? { specs[brand] }

    private static let officialState = OSAllocatedUnfairLock(initialState: false)

    /// Official agent icons: while on, an agent with its own app mark (the manifest's `officialBrand`:
    /// Claude Code's mascot, the Codex mark) resolves to it in ``brand(for:)`` instead of its default
    /// (the Claude spark, the OpenAI logo). Only the agent's own ids switch: a provider id that shares
    /// the default brand (`claude-model`, `openai`, `chatgpt`) keeps it. The Mac app follows
    /// `appearance.officialAgentIcons` (off by default, Austin 2026-12-15); the iPhone app turns it on
    /// at launch.
    public static var officialMarks: Bool {
        get { officialState.withLock { $0 } }
        set { officialState.withLock { $0 = newValue } }
    }

    /// The brand for an agent, harness, alias, binary path or provider id, or nil when it has no mark.
    ///
    /// Matching ignores case and surrounding space, then tries, in order: the whole id; the part after
    /// the last `:` (`acp:claude`); the last path component (`/usr/local/bin/codex`); the first word
    /// (`gemini cli`); the first `-`, `_` or `.` separated part (`codex-acp`). The first candidate the
    /// catalog knows decides, including ids known to have no mark (`prime-agent`).
    /// While ``officialMarks`` is on (or `official` says so), an agent's official mark wins at its
    /// candidate (``officialLookup``).
    public static func brand(for agent: String?, official: Bool? = nil) -> AgentBrandID? {
        guard let agent else { return nil }
        let official = official ?? officialMarks
        for candidate in candidates(agent) {
            if official, let mark = officialLookup[candidate] { return mark }
            if let known = lookup[candidate] { return known }
        }
        return nil
    }

    /// The mark to draw for an agent id, or nil for the generic glyph. With `pointSize`, the
    /// variant for that size (see `AgentBrandSpec.variant(forPointSize:)`).
    public static func spec(forAgent agent: String?, pointSize: Double? = nil) -> AgentBrandSpec? {
        brand(for: agent).flatMap { specs[$0] }.map { spec in pointSize.map(spec.variant(forPointSize:)) ?? spec }
    }

    static func candidates(_ raw: String) -> [String] {
        let id = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !id.isEmpty else { return [] }
        var out = [id]
        func add(_ value: Substring?) {
            guard let value, !value.isEmpty else { return }
            let candidate = String(value)
            if !out.contains(candidate) { out.append(candidate) }
        }
        add(id.split(separator: ":").last)
        add(id.split(separator: "/").last)
        let word = out.last.flatMap { $0.split(whereSeparator: { $0.isWhitespace }).first }
        add(word)
        add(word.flatMap { $0.split(whereSeparator: { "-_.".contains($0) }).first })
        return out
    }
}
