#if os(iOS)
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileShellUI

/// Onboarding pages reserve room for a few body lines so switching pages keeps
/// the visual still. Copy that needs more lines than that must still show in
/// full: the connect page held sideways on an unfolded iPhone Duo used to stop
/// after "Settings > Mobile on".
@MainActor
@Suite struct OnboardingSceneCopyOverflowTests {
    @Test func bodyLongerThanItsReservationIsShownInFull() async throws {
        let message = "Use the same cmux account on both devices. Requires cmux 0.64.25 "
            + "or newer on your Mac. Enable iOS pairing in cmux Settings > Mobile on your Mac."
        // The copy column of the wide onboarding layout is at most 390pt.
        let width: CGFloat = 390
        let host = UIHostingController(rootView: OnboardingSceneCopy(
            title: "Your Mac connects automatically",
            message: message,
            alignment: .leading,
            bodyLineReservation: 3
        )
        .frame(width: width))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: width, height: 800))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        window.layoutIfNeeded()
        for _ in 0..<20 {
            await Task.yield()
        }
        window.layoutIfNeeded()

        let label = try #require(Self.label(showing: message, in: window))
        let fullText = label.textRect(
            forBounds: CGRect(x: 0, y: 0, width: label.bounds.width, height: .greatestFiniteMagnitude),
            limitedToNumberOfLines: 0
        )
        let lineHeight = label.font.lineHeight
        // The premise: at this width the message needs more than three lines.
        #expect(fullText.height > lineHeight * 3 + 1)
        let shown = label.textRect(
            forBounds: label.bounds,
            limitedToNumberOfLines: label.numberOfLines
        )
        #expect(
            shown.height >= fullText.height - 0.5,
            "The label shows \(Int((shown.height / lineHeight).rounded())) of \(Int((fullText.height / lineHeight).rounded())) lines"
        )
    }

    /// Short copy still claims its reserved lines, so switching between
    /// pages with shorter and longer copy keeps the visual still.
    @Test func shortBodyKeepsItsReservedLines() async throws {
        let message = "Your Mac connects automatically."
        let width: CGFloat = 390
        let host = UIHostingController(rootView: OnboardingSceneCopy(
            title: "Your Mac connects automatically",
            message: message,
            alignment: .leading,
            bodyLineReservation: 3
        )
        .frame(width: width))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: width, height: 800))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        window.layoutIfNeeded()
        for _ in 0..<20 {
            await Task.yield()
        }
        window.layoutIfNeeded()

        let label = try #require(Self.label(showing: message, in: window))
        #expect(label.bounds.height >= ceil(label.font.lineHeight * 3))
    }

    private static func label(showing text: String, in view: UIView) -> UILabel? {
        if let label = view as? UILabel, label.text == text {
            return label
        }
        for subview in view.subviews {
            if let found = label(showing: text, in: subview) {
                return found
            }
        }
        return nil
    }
}
#endif
