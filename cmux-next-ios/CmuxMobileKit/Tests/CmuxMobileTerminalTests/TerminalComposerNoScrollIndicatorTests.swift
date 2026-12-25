#if os(iOS)
import Foundation
import Testing
import UIKit
@testable import CmuxMobileTerminal

/// T129 (Aziz, 2026-12-19): no composer shows a scroll indicator. The terminal composer's field
/// is `ComposerReturnTextView`, a `ComposerScrollingTextView`: empty,
/// focused, and with sixteen lines (two past its 14) scrolling inside, neither indicator is on, and
/// turning one on is ignored. Chief's: `ChiefComposerNoScrollIndicatorTests`.
@MainActor
@Suite(.serialized)
struct TerminalComposerNoScrollIndicatorTests {
    @Test func theTerminalComposerNeverShowsAnIndicator() throws {
        let scene = UIApplication.shared.connectedScenes.lazy.compactMap { $0 as? UIWindowScene }.first
        let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: .zero)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        let field = ComposerUITextView()
        field.font = .preferredFont(forTextStyle: .body)
        field.frame = CGRect(x: 16, y: 600, width: 300, height: field.fittingSize(proposedWidth: 300).height)
        window.addSubview(field)
        field.layoutIfNeeded()
        expectNoIndicator(field, "empty")
        field.becomeFirstResponder()
        field.layoutIfNeeded()
        expectNoIndicator(field, "empty, focused")
        for line in 1...16 {
            field.insertText(line == 1 ? "line \(line)" : "\nline \(line)")
            field.frame.size = field.fittingSize(proposedWidth: 300)
            field.layoutIfNeeded()
            field.followCaret()
            expectNoIndicator(field, "after line \(line)")
        }
        #expect(field.textOverflows, "sixteen lines scroll inside its 14-line field")
        field.resignFirstResponder()
    }

    private func expectNoIndicator(_ field: UITextView, _ state: String, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(!field.showsVerticalScrollIndicator && !field.showsHorizontalScrollIndicator,
                "an indicator is on: \(state)", sourceLocation: sourceLocation)
        field.showsVerticalScrollIndicator = true
        field.showsHorizontalScrollIndicator = true
        #expect(!field.showsVerticalScrollIndicator && !field.showsHorizontalScrollIndicator,
                "an indicator turned on stays on: \(state)", sourceLocation: sourceLocation)
        field.showsVerticalScrollIndicator = false
        field.showsHorizontalScrollIndicator = false
    }
}
#endif
