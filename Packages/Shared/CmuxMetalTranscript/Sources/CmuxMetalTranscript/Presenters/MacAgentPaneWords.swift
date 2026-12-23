import CmuxMetalTranscriptCore
import CoreGraphics
import CoreText
import Foundation

/// The faces a reply's words are set in: its prose's, a heading's, a table's, its notes'.
struct MacFaces: Sendable {
    /// The line height every line has at least (``PageLineBox``).
    let line: CGFloat
    /// The words' colour, and whether they are all bold (a heading).
    let ink: MacColor, heavy: Bool
    let regular: CTFont, bold: CTFont, italic: CTFont, boldItalic: CTFont
    let code: CTFont, boldCode: CTFont, italicCode: CTFont
    /// A commit's id (0.92em), a formula as written (0.9em), a footnote's number (0.75em) and a chip's quieter words.
    let mono: CTFont, tex: CTFont, raised: CTFont, quiet: CTFont
    let size: CGFloat

    /// `figures`: every digit as wide (`font-variant-numeric: tabular-nums`).
    /// `families`: the page's code families (``MacAgentPanePresenter/mono(_:bold:in:)``).
    init(_ size: CGFloat, line: CGFloat, code codeSize: CGFloat, in families: [String], ink: MacColor = .text, heavy: Bool = false, figures: Bool = false) {
        let face = figures ? MacAgentPanePresenter.tabular : MacAgentPanePresenter.system
        self.size = size; self.line = line; self.ink = ink; self.heavy = heavy
        regular = face(size, false)
        bold = face(size, true)
        italic = MacAgentPanePresenter.italic(regular)
        boldItalic = MacAgentPanePresenter.italic(bold)
        code = MacAgentPanePresenter.mono(codeSize, in: families)
        boldCode = MacAgentPanePresenter.mono(codeSize, bold: true, in: families)
        italicCode = MacAgentPanePresenter.italic(code)
        mono = MacAgentPanePresenter.mono(size * 0.92, in: families)
        tex = MacAgentPanePresenter.mono(size * 0.9, in: families)
        raised = face(size * 0.75, false)
        quiet = MacAgentPanePresenter.system(12, bold: false)
    }

    /// The font of a line with nothing else on it.
    var own: CTFont { heavy ? bold : regular }

    func font(_ style: RichRun.Style, heavy: Bool) -> CTFont {
        let bold = !style.contains(.regular) && (heavy || style.contains(.bold)), italic = style.contains(.italic)
        if style.contains(.raised) { return raised }
        if style.contains(.math) { return tex }
        if style.contains(.mono) { return mono }
        if style.contains(.quiet) { return quiet }
        if style.contains(.code) { return bold ? boldCode : italic ? italicCode : code }
        return bold ? (italic ? boldItalic : self.bold) : italic ? self.italic : regular
    }
}

/// Builds the display string of a leaf's runs, and then what is drawn around the words of each line: a link's underline, a
/// path's dots, a chip's wash, the line through struck words. Every value is the page's (`LinkChips.tsx`, `chips.css`,
/// `startedSessions.css`, `cmuxLinkChip.css`; measured on 26550e7, verify K1 to K4).
struct RichWords {
    let faces: MacFaces
    private(set) var builder = DisplayBuilder()
    /// A chip or a link: all its characters, its label's, and the address its links have (nil: it has none, or sends a press).
    private var marks: [(whole: NSRange, label: NSRange, link: RichLink, address: Int?)] = []
    private var struck: [(range: NSRange, font: CTFont)] = []
    /// What has a box of its own among them, by its place in the string, and how large it is.
    private(set) var pieces: [Int: RichPiece] = [:]
    private let box: (RichPiece) -> InlineRoom.Box
    /// The equations typeset so far, those among the words by their place, and what is left of them in the block.
    private let known: [Equation: EquationLayout]
    private var typeset: [Int: EquationLayout] = [:]
    private var laid = LaidEquations()
    /// Those with a line of their own.
    private(set) var alone: Set<Int> = []
    /// How far one with a line of its own is from the words around it (conversation.css `.cv-math--display`).
    var margin: CGFloat = 6
    /// They are in a prompt's bubble.
    var asked = false

    init(_ faces: MacFaces, equations: [Equation: EquationLayout] = [:], box: @escaping (RichPiece) -> InlineRoom.Box = { _ in InlineRoom.Box(.zero, margin: .zero) }) {
        self.faces = faces; known = equations; self.box = box
    }

    var codeStyle: InlineCodeStyle {
        let table = faces.line == MacAgentPaneTable.line
        return InlineCodeStyle(background: (asked ? MacColor.bubbleCodeBackground : .inlineCodeBackground).index, radius: table ? 4 : 5, padX: table ? 3 : 5,
                               padY: table ? 0.5 : 0.75, led: true)
    }

    mutating func plain(_ text: String) { builder.append(text, font: faces.regular, color: faces.ink.index) }

    /// Adds `runs`, whose bytes start at `start`. `heavy`: all bold (a heading, a table's first column).
    mutating func append(_ runs: ArraySlice<RichRun>, _ bytes: UnsafeBufferPointer<UInt8>, from start: Int, heavy: Bool) {
        var at = start, index = runs.startIndex
        func take(_ run: RichRun) -> String {
            defer { at += run.length }
            let end = min(at + run.length, bytes.count)
            return at < end ? String(decoding: UnsafeBufferPointer(rebasing: bytes[at..<end]), as: UTF8.self) : ""
        }
        while index < runs.endIndex {
            if let piece = runs[index].piece {
                pieces[builder.utf16Length] = piece
                builder.addRoom(InlineRoom(box(piece)), font: faces.regular, color: faces.ink.index)
                index += 1
                continue
            }
            if let equation = runs[index].equation {
                if let layout = known[equation] {
                    let start = builder.utf16Length
                    typeset[start] = layout
                    if equation.block { alone.insert(start) }
                    builder.addWhole(take(runs[index]), as: layout.box(at: faces.size, alone: equation.block ? margin : nil), font: faces.own, color: faces.ink.index)
                    laid.ranges.append(NSRange(location: start, length: builder.utf16Length - start))
                    index += 1
                    continue
                }
                laid.waits.append(equation)
            }
            guard let link = runs[index].link else {
                add(take(runs[index]), runs[index].style, color: faces.ink, heavy: heavy)
                index += 1
                continue
            }
            let end = runs[index...].firstIndex { $0.link != link } ?? runs.endIndex
            let address = link.press == nil ? link.href.map { builder.addLink($0) } : nil
            let color = Self.ink(link.look, in: faces.ink), begins = builder.utf16Length
            let washed = link.look == .badge
            if washed { room(5, .next, color, address) }
            if let icon = link.icon {
                // A badge's icon is 14 px with 4 after it, another chip's 0.9em with 3.
                let side = washed ? 14 : faces.size * 0.9
                let drawn = InlineRoom.Icon(name: icon, color: (washed || link.look == .quiet ? MacColor.muted : .link).index, side: side,
                                            drop: washed ? 2 : faces.size * 0.12)
                builder.addRoom(InlineRoom(width: side + (washed || link.look == .quiet ? 4 : 3), icon: drawn), font: faces.regular,
                                color: color.index, link: address)
            }
            let label = builder.utf16Length
            var labelEnd = label
            for run in runs[index..<end] {
                if run.style.contains(.quiet) {
                    room(4, .next, color, address)
                    add(take(run), run.style, color: washed ? .quietInk : color, heavy: false, address: address)
                } else {
                    add(take(run), run.style, color: color, heavy: heavy, address: address)
                    labelEnd = builder.utf16Length
                }
            }
            if washed { room(5, .last, color, address) }
            let whole = NSRange(location: begins, length: builder.utf16Length - begins)
            builder.mark(from: begins, breaks: [.place, .away, .reference].contains(link.look) ? .never : .plain)
            if whole.length > 0 { marks.append((whole, NSRange(location: label, length: labelEnd - label), link, address)) }
            index = end
        }
    }

    private mutating func room(_ width: CGFloat, _ keeps: InlineRoom.Keeps, _ color: MacColor, _ address: Int?) {
        builder.addRoom(InlineRoom(width: width, keeps: keeps), font: faces.regular, color: color.index, link: address)
    }

    private mutating func add(_ text: String, _ style: RichRun.Style, color: MacColor, heavy: Bool, address: Int? = nil) {
        guard !text.isEmpty else { return }
        let font = faces.font(style, heavy: heavy), start = builder.utf16Length
        let coded = style.contains(.code) && !style.contains(.mono), raised = style.contains(.raised)
        // Padding stays with the letters it is beside where a line ends: code's in its fill, a footnote's 1 px.
        let pad: CGFloat = coded ? codeStyle.padX : raised ? 1 : 0
        func side(_ keeps: InlineRoom.Keeps) {
            builder.addRoom(InlineRoom(width: pad, keeps: keeps), font: font, color: color.index, link: address, inlineCode: coded)
        }
        if pad > 0 { side(.next) }
        let words = builder.utf16Length
        builder.append(text, font: font, color: color.index, link: address, inlineCode: coded)
        if style.contains(.struck) { struck.append((NSRange(location: words, length: builder.utf16Length - words), font)) }
        if pad > 0 { side(.last) }
        // `vertical-align: super`: a third of the size and one.
        if raised { builder.mark(from: start, raise: faces.size / 3 + 1) }
    }

    private static func ink(_ look: RichLink.Look, in ink: MacColor) -> MacColor {
        switch look {
        case .link, .reference, .command: .link
        case .place, .badge: .text
        case .away, .quiet: .muted
        case .note: .noteInk
        case .words: ink
        }
    }

    // MARK: Equations

    /// The equations of the words, whose boxes `boxes` are, in a block whose right edge is at `right`.
    func equations(_ boxes: [(index: Int, rect: CGRect)], right: CGFloat, fonts: TranscriptFonts) -> DrawnEquations {
        var drawn = DrawnEquations()
        drawn.laid = laid
        for (index, rect) in boxes {
            guard let layout = typeset[index] else { continue }
            let baseline = rect.minY + layout.up * faces.size
            drawn.draw(layout.ink, at: CGPoint(x: rect.minX, y: baseline), size: faces.size, color: faces.ink.index, fonts: fonts)
            if let tag = layout.tag {
                drawn.draw(tag.ink, at: CGPoint(x: right - tag.width * faces.size, y: baseline), size: faces.size, color: faces.ink.index, fonts: fonts)
            }
        }
        return drawn
    }

    // MARK: Around the words

    /// Draws around the words of `lines` (the string's, in order), into `rects`, a control for each chip the page acts on, and where
    /// each link and each chip on a wash is, which the page has cards for.
    func decorate(_ lines: [LaidLine], into rects: inout [PlacedRect], controls: inout [PlacedControl], anchors: inout [PlacedAnchor]) {
        let ascent = CTFontGetAscent(faces.regular).rounded(), descent = CTFontGetDescent(faces.regular).rounded()
        for (range, font) in struck {
            // The line of the `del`, over its words' middle by their own ascent and the paragraph's.
            let up = (2 * CTFontGetAscent(faces.regular) / 3 - CTFontGetAscent(font).rounded()).rounded(.down)
            for piece in Self.pieces(of: range, in: lines) {
                rects.append(PlacedRect(rect: CGRect(x: piece.x, y: piece.line.origin.y + up, width: piece.width, height: 1), color: faces.ink.index))
            }
        }
        for mark in marks {
            let whole = Self.pieces(of: mark.whole, in: lines)
            var target: PointerTarget? = mark.address.map(PointerTarget.link)
            // The height of the words' own line, on one a picture makes taller.
            let boxes = whole.map { piece in
                let top = max(piece.line.top, piece.line.origin.y - faces.line), bottom = min(piece.line.bottom, piece.line.origin.y + faces.line)
                return CGRect(x: piece.x, y: top, width: piece.width, height: bottom - top)
            }
            if let press = mark.link.press, let first = boxes.first {
                target = .control(controls.count)
                let words = InlineRoom.words((builder.string.string as NSString).substring(with: mark.whole))
                var control = PlacedControl(rect: first, action: "press:" + press, label: words, radius: 4)
                control.others = Array(boxes.dropFirst())
                control.isWords = true
                controls.append(control)
            }
            // The box of an inline element: its letters' height, a wash a pixel more. One kept whole in its line is as tall as that.
            let wash: CGFloat = mark.link.look == .badge ? 1 : 0
            let places = mark.link.look == .reference ? boxes : whole.map {
                CGRect(x: $0.x, y: $0.line.origin.y - ascent - wash, width: $0.width, height: ascent + descent + 2 * wash)
            }
            if let target, let first = places.first, [.link, .reference, .badge].contains(mark.link.look) {
                anchors.append(PlacedAnchor(on: target, rect: places.dropFirst().reduce(first) { $0.union($1) }))
            }
            switch mark.link.look {
            case .badge:
                for box in places {
                    rects.append(PlacedRect(rect: box, color: MacColor.inlineCodeBackground.index, radius: 4))
                    if let target { rects.append(Self.drawn(box, .badgeHover, radius: 4, on: target, shows: true)) }
                }
            case .link, .reference:
                for piece in Self.pieces(of: mark.label, in: lines) {
                    let line = CGRect(x: piece.x, y: piece.line.origin.y + 3, width: piece.width, height: 1)
                    guard let target else { rects.append(PlacedRect(rect: line, color: MacColor.linkLine.index)); continue }
                    rects.append(Self.drawn(line, .linkLine, on: target, shows: false))
                    rects.append(Self.drawn(line, .link, on: target, shows: true))
                }
            case .place, .away:
                let color: MacColor = mark.link.look == .away ? .mutedDots : .dots, halo: MacColor = mark.link.look == .away ? .mutedHalo : .halo
                for piece in Self.pieces(of: mark.label, in: lines) {
                    let y = piece.line.origin.y + 3
                    for x in stride(from: piece.x, to: piece.x + piece.width, by: 2) {
                        for (dy, ink) in [(-1, halo), (0, color), (1, halo)] {
                            let dot = CGRect(x: x, y: y + CGFloat(dy), width: 1, height: 1)
                            rects.append(target.map { Self.drawn(dot, ink, on: $0, shows: false) } ?? PlacedRect(rect: dot, color: ink.index))
                        }
                    }
                    if let target { rects.append(Self.drawn(CGRect(x: piece.x, y: y, width: piece.width, height: 1), color, on: target, shows: true)) }
                }
            case .command, .quiet, .note, .words: break
            }
        }
    }

    private static func drawn(_ rect: CGRect, _ color: MacColor, radius: Float = 0, on target: PointerTarget, shows: Bool) -> PlacedRect {
        var placed = PlacedRect(rect: rect, color: color.index, radius: radius)
        placed.pointed = (target, shows)
        return placed
    }

    /// Where `range` is drawn, a piece a line, without the spaces a line ends at. `lines` are in the string's order.
    static func pieces(of range: NSRange, in lines: [LaidLine]) -> [(line: LaidLine, x: CGFloat, width: CGFloat)] {
        guard range.length > 0 else { return [] }
        var low = 0, high = lines.count
        while low < high {
            let middle = (low + high) / 2
            if NSMaxRange(lines[middle].range) <= range.location { low = middle + 1 } else { high = middle }
        }
        var pieces: [(line: LaidLine, x: CGFloat, width: CGFloat)] = []
        for line in lines[low...] {
            guard line.range.location < NSMaxRange(range) else { break }
            let from = max(range.location, line.range.location), to = min(NSMaxRange(range), NSMaxRange(line.range))
            let inked = CGFloat(CTLineGetTypographicBounds(line.line, nil, nil, nil) - CTLineGetTrailingWhitespaceWidth(line.line))
            let x0 = CTLineGetOffsetForStringIndex(line.line, from, nil), x1 = min(CTLineGetOffsetForStringIndex(line.line, to, nil), inked)
            if x1 > x0 { pieces.append((line, line.origin.x + x0, x1 - x0)) }
        }
        return pieces
    }
}
