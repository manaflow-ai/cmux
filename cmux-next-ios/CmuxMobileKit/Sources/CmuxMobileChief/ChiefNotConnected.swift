import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// What Chief's conversation says in its own place when there is nothing to show: no Mac is
/// connected, and this phone keeps none of the conversation (a first sign-in, or history that
/// was removed). Aziz, 2026-12-13: "If nothing on disks exists show a pretty looking content
/// uneavilanle banner indicating the connection isnt there."
///
/// It is the system's content-unavailable view, not a bar: with messages kept on the phone the
/// conversation shows them and says nothing about the connection (``ChiefQuestionBar/displayed(_:)``).
public struct ChiefNotConnected: Equatable, Sendable {
    /// The Mac Chief runs on, when the phone knows its name.
    public var macName: String?

    public init(macName: String?) {
        self.macName = macName
    }

    public var title: String {
        guard let macName, !macName.isEmpty else {
            return String(localized: "mobile.chief.notConnected.titleUnnamed", defaultValue: "Not Connected to Your Mac", bundle: .module)
        }
        return String(localized: "mobile.chief.notConnected.title", defaultValue: "Not Connected to \(macName)", bundle: .module)
    }

    public var message: String {
        String(localized: "mobile.chief.notConnected.message",
               defaultValue: "Chief runs on your Mac. Open cmux there and this conversation loads when this iPhone connects.",
               bundle: .module)
    }

    /// A Mac with a warning badge.
    public static let symbol = "desktopcomputer.trianglebadge.exclamationmark"
    /// How tall the symbol gets at most, in points (it is about 48 at the default text size).
    public static let symbolMaxHeight: CGFloat = 72

    #if canImport(UIKit)
    /// The system's empty-content look: the symbol, the title and one line on what brings the
    /// conversation back, over the conversation's own background.
    @MainActor public var configuration: UIContentUnavailableConfiguration {
        var configuration = UIContentUnavailableConfiguration.empty()
        configuration.image = UIImage(systemName: Self.symbol)
        // The symbol grows with the text size up to here: at the accessibility sizes the room is
        // the words' (the view scrolls when they need more than there is).
        configuration.imageProperties.maximumSize = CGSize(width: 0, height: Self.symbolMaxHeight)
        configuration.text = title
        configuration.secondaryText = message
        configuration.background = .clear()
        return configuration
    }
    #endif
}
