import CmuxDesignSystem
import CmuxDomain
import SwiftUI

/// A Chief's avatar: its avatar text white on Messages' contact gradient circle, the one drawing
/// of a Chief in the list and its pinned tiles.
struct ChiefMonogram: View {
    let text: String
    let size: CGFloat

    var body: some View {
        Circle()
            .fill(LinearGradient(
                colors: [ChiefsPalette.monogramTop.color, ChiefsPalette.monogramBottom.color],
                startPoint: .top, endPoint: .bottom
            ))
            .overlay {
                Text(verbatim: text)
                    // Sized to the circle, not to the text size.
                    .font(.system(size: size * 0.4, weight: .semibold, design: .rounded))
                    .foregroundStyle(ChiefsPalette.monogramInk)
            }
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }

    /// One or two letters for a name's monogram ("Build Bot" → "BB").
    nonisolated static func initials(_ name: String) -> String {
        let words = name.split(whereSeparator: \.isWhitespace)
        let letters = String(words.prefix(2).compactMap(\.first)).uppercased()
        return letters.isEmpty ? "?" : letters
    }
}

extension Chief {
    /// What the monogram draws: the Chief's own avatar text, else its name's initials.
    var monogramText: String {
        if let avatar, !avatar.isEmpty { return avatar }
        return ChiefMonogram.initials(name)
    }

    /// The tag under a Chief's name: "Main" for the main Chief, then where it runs
    /// ("Main · Cloud", "Ada's Mac Studio").
    var tag: String? {
        let place: String? = switch home {
        case .cloud: String(localized: "Cloud")
        case let .mac(_, name): name.isEmpty ? nil : name
        }
        let parts = [isMain ? String(localized: "Main") : nil, place].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " \u{00B7} ")
    }
}
