import CmuxMetalTranscriptCore
import CoreGraphics
import CoreText
import os

/// What of the page's look (webviews chatDisplay.ts: Chat Text Width, the code font, a transcript look and its sizes) the transcript is
/// drawn in, as the page told it.
public struct MacPageLook: Codable, Equatable, Sendable {
    /// Whether the rest is the default look, which is the one drawn here: the pane shows the page's own transcript while it is not.
    public var plain: Bool
    /// The column's most, in pixels on screen (0: the pane's width); none: 800.
    public var column: Double?
    /// The families of its code font, the first that is there drawn; none: the default one.
    public var mono: [String]?

    public init(plain: Bool, column: Double? = nil, mono: [String]? = nil) { self.plain = plain; self.column = column; self.mono = mono }
}

/// The faces of the page's code, and of what has code among its words.
struct MacCodeFaces: Sendable {
    let families: [String]
    let inline: CTFont, table: CTFont, tableBold: CTFont, key: CTFont
    let code: CTFont, italic: CTFont, bold: CTFont
    let words: MacAgentPanePresenter.RichFaces, pieces: MacAgentPanePresenter.PieceFaces
    /// The column's most, in pixels on screen; 0: the pane's width.
    var most: CGFloat = 800

    init(_ families: [String] = []) {
        self.families = families
        let mono = { (size: CGFloat, bold: Bool) in MacAgentPanePresenter.mono(size, bold: bold, in: families) }
        (inline, table, tableBold, key) = (mono(13, false), mono(11.375, false), mono(11.375, true), mono(11, false))
        code = mono(12, false)
        italic = MacAgentPanePresenter.italic(code)
        bold = mono(12, true)
        words = MacAgentPanePresenter.RichFaces(in: families)
        pieces = MacAgentPanePresenter.PieceFaces(in: families)
    }
}

extension MacAgentPanePresenter {
    var inlineCode: CTFont { worn.withLockUnchecked { $0.inline } }
    var code: CTFont { worn.withLockUnchecked { $0.code } }
    var codeItalic: CTFont { worn.withLockUnchecked { $0.italic } }
    var codeBold: CTFont { worn.withLockUnchecked { $0.bold } }
    var tableCode: CTFont { worn.withLockUnchecked { $0.table } }
    var tableBoldCode: CTFont { worn.withLockUnchecked { $0.tableBold } }
    /// An argument's name and a call's own (MacAgentPaneToolDetail; `--font-mono` is `--cv-mono`).
    var keyFont: CTFont { worn.withLockUnchecked { $0.key } }
    /// The faces of a reply the page parsed (MacAgentPaneRich), and of what a prompt was sent with.
    var faces: RichFaces { worn.withLockUnchecked { $0.words } }
    var pieceFaces: PieceFaces { worn.withLockUnchecked { $0.pieces } }

    /// Draws in the page's `look` from the next layout on. Whether anything is to be laid out again.
    @discardableResult
    public func setLook(_ look: MacPageLook) -> Bool {
        let families = look.mono ?? [], most = look.column.map { CGFloat($0) } ?? 800
        let now = worn.withLockUnchecked { ($0.families, $0.most) }
        guard now != (families, most) else { return false }
        var faces = now.0 == families ? worn.withLockUnchecked { $0 } : MacCodeFaces(families)
        faces.most = most
        let made = faces
        worn.withLockUnchecked { $0 = made }
        return true
    }
}
