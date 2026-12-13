import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// What Chief's conversation says in its own place when there is nothing to show: no Mac is
/// connected, and this phone keeps none of the conversation (a first sign-in, or history that
/// was removed). Aziz, 2026-12-13: "If nothing on disks exists show a pretty looking content
/// uneavilanle banner indicating the connection isnt there."
///
/// It carries one action, Try Again, which dials the Mac's link again; while that try runs the
/// conversation shows its spinner. It is the system's content-unavailable view, not a bar: with messages kept on the phone the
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

    /// The state's one action: the link to the Mac is dialed again now.
    public var tryAgainTitle: String {
        String(localized: "mobile.chief.failure.tryAgain", defaultValue: "Try Again", bundle: .module)
    }

    #if canImport(UIKit)
    /// The system's empty-content look: the symbol, the title, one line on what brings the
    /// conversation back and Try Again, over the conversation's own background. A connection state
    /// shows at once only with the one button that acts on it (`tryAgain`; nil where nothing can
    /// dial, and then no button shows).
    @MainActor public func configuration(tryAgain: (@MainActor () -> Void)?) -> UIContentUnavailableConfiguration {
        var configuration = UIContentUnavailableConfiguration.empty()
        configuration.image = UIImage(systemName: Self.symbol)
        configuration.text = title
        configuration.secondaryText = message
        configuration.background = .clear()
        if let tryAgain {
            var button = UIButton.Configuration.bordered()
            button.cornerStyle = .capsule
            button.title = tryAgainTitle
            configuration.button = button
            configuration.buttonProperties.primaryAction = UIAction { _ in tryAgain() }
        }
        return configuration
    }
    #endif
}
