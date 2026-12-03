import SwiftUI

/// The cmux chevron, as a shape so it takes any fill.
public struct LogoMark: Shape {
    public init() {}

    public func path(in rect: CGRect) -> Path {
        // The mark in its 256 box: M91 65 L179 128 L91 191 L91 151 L139 128 L91 105 Z,
        // fitted to its own bounds (x 91...179, y 65...191) and centered.
        let width: CGFloat = 88, height: CGFloat = 126
        let scale = min(rect.width / width, rect.height / height)
        let originX = rect.midX - width * scale / 2, originY = rect.midY - height * scale / 2
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: originX + (x - 91) * scale, y: originY + (y - 65) * scale)
        }
        var path = Path()
        path.move(to: point(91, 65))
        path.addLine(to: point(179, 128))
        path.addLine(to: point(91, 191))
        path.addLine(to: point(91, 151))
        path.addLine(to: point(139, 128))
        path.addLine(to: point(91, 105))
        path.closeSubpath()
        return path
    }
}

/// A rounded-square avatar in a team's color with one glyph: an emoji, or a letter in white.
///
/// `glyph` nil draws the name's first letter; `""` draws the color alone.
public struct Avatar: View {
    let name: String
    let colorHex: String?
    let glyph: String?
    let size: CGFloat?
    @Environment(\.theme) private var theme

    public init(name: String, colorHex: String? = nil, glyph: String? = nil, size: CGFloat? = nil) {
        self.name = name
        self.colorHex = colorHex
        self.glyph = glyph
        self.size = size
    }

    public var body: some View {
        let side = size ?? theme.metrics.teamAvatar
        let radius = side * (theme.metrics.radii.avatar / theme.metrics.teamAvatar)
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        ZStack {
            if let colorHex {
                shape.fill(TeamColor.token(forStoredHex: colorHex))
            } else {
                shape.fill(theme.colors.surfaceRaised)
            }
            let text = glyph ?? String(name.prefix(1)).uppercased()
            if Self.isEmoji(text) {
                Text(verbatim: text).font(.system(size: side * 0.61))
            } else if !text.isEmpty {
                Text(verbatim: text)
                    .font(.system(size: side * 0.47, weight: .semibold))
                    .foregroundStyle(colorHex == nil ? AnyShapeStyle(theme.colors.label) : AnyShapeStyle(.white))
                    .minimumScaleFactor(0.5)
            }
        }
        .frame(width: side, height: side)
        .accessibilityHidden(true)
    }

    /// True for a grapheme that draws as color emoji; false for letters, digits and text symbols.
    public static func isEmoji(_ glyph: String) -> Bool {
        guard let character = glyph.first else { return false }
        let scalars = character.unicodeScalars
        if scalars.contains(where: { $0.properties.isEmojiPresentation }) { return true }
        return scalars.count > 1 && scalars.contains { $0.properties.isEmoji && $0.value > 0x7F }
    }
}

/// What a status dot says.
public enum StatusTone: Sendable, Hashable, CaseIterable {
    case online, working, needsYou, failed, offline

    func token(_ colors: ThemeColors) -> ColorToken {
        switch self {
        case .online: colors.success
        case .working: colors.label2
        case .needsYou: colors.needsYou
        case .failed: colors.danger
        case .offline: colors.offline
        }
    }
}

/// A small presence or status dot.
public struct StatusDot: View {
    let tone: StatusTone
    let size: CGFloat?
    @Environment(\.theme) private var theme

    public init(_ tone: StatusTone, size: CGFloat? = nil) {
        self.tone = tone
        self.size = size
    }

    public var body: some View {
        let side = size ?? theme.metrics.statusDot
        Circle().fill(tone.token(theme.colors)).frame(width: side, height: side).accessibilityHidden(true)
    }
}

/// A count in a capsule, for a row's trailing edge.
public struct CountBadge: View {
    let count: Int
    @Environment(\.theme) private var theme

    public init(_ count: Int) {
        self.count = count
    }

    public var body: some View {
        if count > 0 {
            Text(count, format: .number)
                .font(theme.type.meta.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(theme.colors.onAccent)
                .padding(.horizontal, 7)
                .frame(minWidth: 22, minHeight: 22)
                .background(theme.colors.accent, in: .capsule)
        }
    }
}
