import SwiftUI

/// The New Workspace panel's glyph families (Developer > Switches > New Workspace Glyphs,
/// `devswitch.compose.glyphs`). Aziz, 2026-12-14: the stock symbols are "too generic and used in a lot of
/// other products". Each family draws every row its own way on a 24-unit grid; `symbols` keeps today's.
enum ComposeGlyphFamily: String, CaseIterable {
    /// Today's SF Symbols.
    case symbols
    /// Every glyph is a cmux window, its sidebar on the left and the workspace's content on the right.
    case sidebar
    /// One geometric line language with new metaphors: a planet, a comet's trail, a tray, three circles.
    case orbit
    /// Bitmaps on the terminal's own cell grid.
    case pixel
    /// Solid custom shapes over a 40% back layer.
    case duotone
    /// The shell's own marks in SF Mono: `@`, `>_`, `://`, `!!`, `~/`, `{}`.
    case prompt

    init(_ raw: String) { self = Self(rawValue: raw) ?? .symbols }
}

/// Which row a glyph is for, from the SF Symbol the row names today.
enum ComposeGlyphRole {
    case agentChat, agent, terminal, browser, recent, folders, openFolder, group, mac

    init?(symbol: String) {
        switch symbol {
        case "bubble.left.and.bubble.right": self = .agentChat
        case "sparkle": self = .agent
        case "apple.terminal": self = .terminal
        case "globe": self = .browser
        case "clock.arrow.circlepath": self = .recent
        case "folder": self = .folders
        case "folder.badge.plus": self = .openFolder
        case "rectangle.stack.badge.plus": self = .group
        case "desktopcomputer": self = .mac
        default: return nil
        }
    }
}

/// One layer of a glyph: an outline or a fill in SVG path syntax on the 24-unit grid, or a mono mark.
enum ComposeGlyphPart {
    case stroke(String, Double)
    case fill(String, Double)
    /// A fill whose inner subpaths are holes (even-odd), like the eyes cut out of a block.
    case cutout(String, Double)
    case text(String, Double)
}

/// A custom glyph drawn at `size` points square, in the current foreground style.
struct ComposeGlyphView: View {
    let parts: [ComposeGlyphPart]
    let size: CGFloat

    var body: some View {
        ZStack {
            ForEach(parts.indices, id: \.self) { index in
                layer(parts[index])
            }
        }
        .frame(width: size, height: size)
    }

    @ViewBuilder private func layer(_ part: ComposeGlyphPart) -> some View {
        let scale = size / 24
        switch part {
        case let .stroke(d, opacity):
            ComposeGlyphShape(d: d)
                .stroke(style: StrokeStyle(lineWidth: 1.7 * scale, lineCap: .round, lineJoin: .round))
                .opacity(opacity)
        case let .fill(d, opacity):
            ComposeGlyphShape(d: d).opacity(opacity)
        case let .cutout(d, opacity):
            ComposeGlyphShape(d: d).fill(style: FillStyle(eoFill: true)).opacity(opacity)
        case let .text(mark, opacity):
            Text(verbatim: mark)
                .font(.system(size: (mark.count <= 2 ? 15 : 11.5) * scale, weight: .semibold, design: .monospaced))
                .tracking(-0.6 * scale)
                .fixedSize()
                .opacity(opacity)
        }
    }
}

/// An SVG path (absolute M, L, Q, C and Z only) on the 24-unit grid, scaled to its frame.
struct ComposeGlyphShape: Shape {
    let d: String

    func path(in rect: CGRect) -> Path {
        let unit = Self.parse(d)
        let scale = min(rect.width, rect.height) / 24
        return unit.applying(CGAffineTransform(scaleX: scale, y: scale)
            .concatenating(CGAffineTransform(translationX: rect.minX, y: rect.minY)))
    }

    static func parse(_ d: String) -> Path {
        var path = Path()
        var tokens = d.split(separator: " ")[...]
        func point() -> CGPoint? {
            guard let x = tokens.popFirst().flatMap({ Double($0) }),
                  let y = tokens.popFirst().flatMap({ Double($0) }) else { return nil }
            return CGPoint(x: x, y: y)
        }
        while let command = tokens.popFirst() {
            switch command {
            case "M": if let p = point() { path.move(to: p) }
            case "L": if let p = point() { path.addLine(to: p) }
            case "Q": if let c = point(), let p = point() { path.addQuadCurve(to: p, control: c) }
            case "C":
                if let c1 = point(), let c2 = point(), let p = point() {
                    path.addCurve(to: p, control1: c1, control2: c2)
                }
            case "Z": path.closeSubpath()
            default: break
            }
        }
        return path
    }
}
