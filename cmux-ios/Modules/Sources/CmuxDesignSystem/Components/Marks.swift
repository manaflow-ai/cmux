import SwiftUI
import UIKit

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

/// The app icon's chevron in its own colors (cyan to indigo, left to right), `height` tall.
public struct BrandChevron: View {
    let height: CGFloat

    public init(height: CGFloat) {
        self.height = height
    }

    public var body: some View {
        BrandMark.path(at: .zero, height: height)
            .fill(LinearGradient(stops: BrandMark.ramp, startPoint: .leading, endPoint: .trailing))
            .frame(width: height * BrandMark.aspect, height: height)
            .accessibilityHidden(true)
    }
}

/// The lockup: the app icon's chevron beside the word "cmux", as the welcome settles on it.
///
/// The chevron is 1.42 x-heights tall, centered on the word's x-height, 0.42 x-heights before it.
/// The welcome draws the word in its own bundled face; here it is the system's semibold.
public struct Wordmark: View {
    @ScaledMetric(relativeTo: .title2) private var scaledSize: CGFloat = 22
    let fixedSize: CGFloat?

    /// - Parameter size: The word's point size; nil is the `wordmark` role's 22 pt, growing with the text.
    public init(size: CGFloat? = nil) {
        self.fixedSize = size
    }

    public var body: some View {
        let size = fixedSize ?? scaledSize
        let xHeight = UIFont.systemFont(ofSize: size, weight: .semibold).xHeight
        let chevron = xHeight * 1.42
        HStack(alignment: .firstTextBaseline, spacing: xHeight * 0.42) {
            BrandChevron(height: chevron)
                // Centered on the x-height: it reaches as far under the baseline as over the x.
                .alignmentGuide(.firstTextBaseline) { $0[.bottom] - (chevron - xHeight) / 2 }
            Text(verbatim: "cmux")
                .font(.system(size: size, weight: .semibold))
                .tracking(-size * 0.025)
                .foregroundStyle(Palette.label)
        }
        .accessibilityElement()
        .accessibilityLabel("cmux")
        .accessibilityAddTraits(.isHeader)
    }
}

/// A small filled circle that says what state something is in.
public struct StatusDot: View {
    public enum Kind: Sendable, CaseIterable {
        case online, offline, working, needsYou, failed, unread
        /// A workspace whose agent waits for the person: the list's yellow disc.
        case waiting

        var token: ColorToken {
            switch self {
            case .online: Palette.success
            case .offline: Palette.offline
            case .working, .waiting: Palette.warning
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
            case .needsYou, .waiting: "Needs you"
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
            .animation(Motion.snap.animation.unlessReduceMotion, value: state)
            .accessibilityElement()
            .accessibilityLabel(state.name)
    }
}

/// A round avatar.
///
/// - `monogram`: white rounded initials on the slate gradient. A Chief, a contact.
/// - `initial(of:)`: a name's initials (up to two) on `surfaceRaised`. The person's own account.
/// - `symbol`: a symbol on `surfaceRaised`.
/// - `mark`: the cmux mark on `surfaceRaised`.
///
/// Never a brand color.
public struct Avatar: View {
    public enum Content: Sendable, Equatable {
        case symbol(String)
        case initial(of: String)
        /// The cmux mark. The app draws a Chief as a `monogram`; this is for cmux itself.
        case mark
        /// The given text (one or two letters) on the monogram gradient.
        case monogram(String)
    }

    let content: Content
    let baseSize: CGFloat
    let background: ColorToken
    let scalesWithText: Bool
    @ScaledMetric(relativeTo: .body) private var textScale: CGFloat = 1

    /// - Parameters:
    ///   - background: The circle under a symbol, initials or the mark; `avatarOnGrouped` where
    ///     the avatar sits on the grouped ground with no row behind it.
    ///   - scalesWithText: The avatar grows with Dynamic Type, up to twice `size` (the account's
    ///     initials in Settings).
    public init(
        _ content: Content,
        size: CGFloat = Sizing.avatar,
        background: ColorToken = Palette.surfaceRaised,
        scalesWithText: Bool = false
    ) {
        self.content = content
        baseSize = size
        self.background = background
        self.scalesWithText = scalesWithText
    }

    private var size: CGFloat { Self.side(baseSize, textScale: scalesWithText ? textScale : 1) }

    /// An avatar's side at a text scale: it grows with the text to twice its size at most.
    public nonisolated static func side(_ size: CGFloat, textScale: CGFloat) -> CGFloat {
        size * min(textScale, 2)
    }

    /// A name's initials: the first letters of its first two words, uppercased; "?" for no name.
    public nonisolated static func initials(of name: String) -> String {
        let letters = name.split(separator: " ").prefix(2).compactMap(\.first).map(String.init).joined()
        return letters.isEmpty ? "?" : letters.uppercased()
    }

    public var body: some View {
        ZStack {
            switch content {
            case let .symbol(name):
                Circle().fill(background)
                Image(systemName: name)
                    .font(.system(size: size * 0.42, weight: .regular))
                    .foregroundStyle(Palette.label)
            case let .initial(name):
                Circle().fill(background)
                Text(verbatim: Self.initials(of: name))
                    .font(.system(size: size * 0.38, weight: .semibold))
                    .foregroundStyle(Palette.label)
            case .mark:
                Circle().fill(background)
                CmuxMark().fill(Palette.label).frame(width: size * 0.3, height: size * 0.42)
            case let .monogram(text):
                Circle().fill(LinearGradient(
                    colors: [Palette.monogramTop.color, Palette.monogramBottom.color],
                    startPoint: .top, endPoint: .bottom
                ))
                Text(verbatim: text)
                    .font(.system(size: size * 0.4, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// A team's avatar: a continuous rounded square in the team's color with its glyph centered.
///
/// `glyph` is the stored glyph: nil draws the name's first letter, `""` draws nothing (the color
/// alone), and any other value is the one character the person typed: an emoji at emoji size, or
/// a letter, digit or symbol in white like the initial.
///
/// `transparent` (only with a typed character) drops the fill: the character sits on whatever is
/// behind the badge, inside a hairline outline, and a letter, digit or symbol is drawn in `label`.
public struct TeamAvatar: View {
    let name: String
    let colorHex: String?
    let glyph: String?
    let baseSize: CGFloat
    let transparent: Bool
    let scalesWithText: Bool
    @ScaledMetric(relativeTo: .body) private var textScale: CGFloat = 1

    /// - Parameter scalesWithText: The avatar grows with Dynamic Type, up to twice `size` (the
    ///   team's row in Settings).
    public init(
        name: String,
        colorHex: String?,
        glyph: String? = nil,
        size: CGFloat = Sizing.teamAvatar,
        transparent: Bool = false,
        scalesWithText: Bool = false
    ) {
        self.name = name
        self.colorHex = colorHex
        self.glyph = glyph
        baseSize = size
        self.transparent = transparent
        self.scalesWithText = scalesWithText
    }

    private var size: CGFloat { Avatar.side(baseSize, textScale: scalesWithText ? textScale : 1) }

    /// Transparent only over a typed character: never an empty badge.
    private var isTransparent: Bool { transparent && glyph?.isEmpty == false }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * (Radius.avatar / Sizing.teamAvatar), style: .continuous)
        ZStack {
            if isTransparent {
                shape.strokeBorder(Palette.separator, lineWidth: 1)
            } else if let colorHex {
                shape.fill(Palette.team(hex: colorHex))
            } else {
                shape.fill(Palette.fill)
            }
            switch glyph {
            case nil:
                letter(String(name.prefix(1)).uppercased())
            case let glyph? where glyph.isEmpty:
                EmptyView()
            case let glyph? where Self.isEmoji(glyph):
                Text(verbatim: glyph).font(.system(size: size * 0.61))
            case let glyph?:
                letter(glyph)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    private func letter(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.system(size: size * 0.47, weight: .semibold))
            .foregroundStyle(isTransparent ? AnyShapeStyle(Palette.label) : AnyShapeStyle(.white))
            .minimumScaleFactor(0.5)
    }

    /// True for a grapheme that draws as color emoji (keycaps, flags and joined sequences included).
    nonisolated static func isEmoji(_ glyph: String) -> Bool {
        guard let character = glyph.first else { return false }
        let scalars = character.unicodeScalars
        if scalars.contains(where: { $0.properties.isEmojiPresentation }) { return true }
        // Text-default emoji become emoji with a variation selector or in a sequence.
        return scalars.count > 1 && scalars.contains(where: { $0.properties.isEmoji && $0.value > 0x7F })
    }
}
