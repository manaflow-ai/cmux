import SwiftUI

/// The cmux chevron mark, drawn as a shape so it takes any fill.
public struct CmuxMark: Shape {
    public init() {}

    public func path(in rect: CGRect) -> Path {
        // The brand path in a 256 box: M91 65 L179 128 L91 191 L91 151 L139 128 L91 105 Z,
        // normalized to the chevron's own bounds (x 91...179, y 65...191) and centered.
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

/// The mark beside the "cmux" wordmark.
public struct Wordmark: View {
    public init() {}

    public var body: some View {
        HStack(spacing: Spacing.s) {
            CmuxMark().fill(Palette.label).frame(width: 18, height: 24)
            Text(verbatim: "cmux").font(Typeface.wordmark).foregroundStyle(Palette.label)
        }
        .accessibilityElement()
        .accessibilityLabel("cmux")
    }
}

/// A small filled circle that says what state something is in.
public struct StatusDot: View {
    public enum Kind: Sendable, CaseIterable {
        case online, offline, working, needsYou, failed, unread

        var token: ColorToken {
            switch self {
            case .online: Palette.success
            case .offline: Palette.offline
            case .working: Palette.warning
            case .needsYou: Palette.needsYou
            case .failed: Palette.danger
            case .unread: Palette.label
            }
        }

        public var name: String {
            switch self {
            case .online: "Online"
            case .offline: "Offline"
            case .working: "Working"
            case .needsYou: "Needs you"
            case .failed: "Failed"
            case .unread: "Unread"
            }
        }
    }

    let state: Kind
    let size: CGFloat

    public init(_ state: Kind, size: CGFloat = Sizing.statusDot) {
        self.state = state
        self.size = size
    }

    public var body: some View {
        Circle()
            .fill(state.token)
            .frame(width: size, height: size)
            .accessibilityElement()
            .accessibilityLabel(state.name)
    }
}

/// A round avatar: a symbol or the name's initial on `surfaceRaised`. Never a brand color.
public struct Avatar: View {
    public enum Content: Sendable, Equatable {
        case symbol(String)
        case initial(of: String)
        /// The cmux mark, for a Chief.
        case mark
    }

    let content: Content
    let size: CGFloat

    public init(_ content: Content, size: CGFloat = Sizing.avatar) {
        self.content = content
        self.size = size
    }

    public var body: some View {
        ZStack {
            Circle().fill(Palette.surfaceRaised)
            switch content {
            case let .symbol(name):
                Image(systemName: name)
                    .font(.system(size: size * 0.42, weight: .regular))
                    .foregroundStyle(Palette.label)
            case let .initial(name):
                Text(verbatim: String(name.trimmingCharacters(in: .whitespaces).prefix(1)).uppercased())
                    .font(.system(size: size * 0.44, weight: .semibold))
                    .foregroundStyle(Palette.label)
            case .mark:
                CmuxMark().fill(Palette.label).frame(width: size * 0.3, height: size * 0.42)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// A team's avatar: a continuous rounded square in the team's color with its glyph centered.
/// A nil glyph draws the name's first letter; an empty one draws the color alone.
public struct TeamAvatar: View {
    let name: String
    let colorHex: String?
    let glyph: String?
    let size: CGFloat

    public init(name: String, colorHex: String?, glyph: String? = nil, size: CGFloat = Sizing.teamAvatar) {
        self.name = name
        self.colorHex = colorHex
        self.glyph = glyph
        self.size = size
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * (Radius.avatar / Sizing.teamAvatar), style: .continuous)
        let text = glyph ?? String(name.prefix(1)).uppercased()
        ZStack {
            if let colorHex {
                shape.fill(Palette.team(hex: colorHex))
            } else {
                shape.fill(Palette.fillSelected)
            }
            if Self.isEmoji(text) {
                Text(verbatim: text).font(.system(size: size * 0.61))
            } else {
                Text(verbatim: text)
                    .font(.system(size: size * 0.47, weight: .semibold))
                    .foregroundStyle(colorHex == nil ? AnyShapeStyle(Palette.label) : AnyShapeStyle(.white))
                    .minimumScaleFactor(0.5)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    /// True for a grapheme that draws as color emoji (keycaps, flags and joined sequences included).
    static func isEmoji(_ glyph: String) -> Bool {
        guard let character = glyph.first else { return false }
        let scalars = character.unicodeScalars
        if scalars.contains(where: { $0.properties.isEmojiPresentation }) { return true }
        return scalars.count > 1 && scalars.contains(where: { $0.properties.isEmoji && $0.value > 0x7F })
    }
}
