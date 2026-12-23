import CmuxMetalTranscriptCore
import CoreGraphics
import CoreText

/// An icon of the cmux pack as the page draws it (icons/IconSvg.tsx), written in the name the glyph atlas knows it by.
public struct MacPackIcon: Equatable, Sendable {
    public var name: String
    /// Degrees it is turned by, clockwise: an open disclosure is the closed one turned.
    public var turned: Int
    /// A label line's (`Icon` `row`): its lines are as thick at the size the line crops the grid to.
    public var row: Bool
    /// The selected drawing.
    public var solid: Bool

    public init(_ name: String, turned: Int = 0, row: Bool = false, solid: Bool = false) {
        self.name = name; self.turned = turned; self.row = row; self.solid = solid
    }

    private static let prefix = "cmux-icon:"

    public var atlasName: String {
        Self.prefix + name + (turned == 0 ? "" : "|\(turned)") + (row ? "|row" : "") + (solid ? "|solid" : "")
    }

    /// nil: not one of the pack's.
    public init?(atlasName: String) {
        guard atlasName.hasPrefix(Self.prefix) else { return nil }
        let parts = atlasName.dropFirst(Self.prefix.count).split(separator: "|")
        self.init(parts.first.map(String.init) ?? "", turned: parts.lazy.compactMap { Int($0) }.first ?? 0,
                  row: parts.dropFirst().contains("row"), solid: parts.dropFirst().contains("solid"))
    }
}

extension MacAgentPanePresenter {
    /// `CopyButton`'s Check.
    public var doneIcon: String? { MacPackIcon("action.confirm").atlasName }

    /// What a row's chevron takes of its line, after the words.
    static let chevronRoom: CGFloat = 13.8125

    /// A disclosure's chevron after words that end at `end`, on a line whose middle is `mid` (conversation.css
    /// `--cv-chevron-gap`, `--cv-chevron-glyph`): a 12 px box, by default as far from the words as a row's is.
    static func chevron(after end: CGFloat, gap: CGFloat = chevronRoom - 12, mid: CGFloat, open: Bool, color: ColorIndex = MacColor.muted.index) -> PlacedIcon {
        PlacedIcon(rect: CGRect(x: end + gap, y: mid - 6, width: 12, height: 12),
                   name: MacPackIcon("disclosure.collapsed", turned: open ? 90 : 0).atlasName, color: color)
    }

    /// Adds `points` with no words in them, which copy as a space.
    static func space(_ points: CGFloat, font: CTFont, color: MacColor, to builder: inout DisplayBuilder) {
        builder.append(" ", font: font, color: color.index, kern: points - lineWidth(" ", font))
    }
}
