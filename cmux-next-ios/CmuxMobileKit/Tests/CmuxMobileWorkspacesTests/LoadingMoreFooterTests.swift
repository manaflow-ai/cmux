#if os(iOS)
import CmuxMobileDesign
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// The "Loading workspaces…" line under a list still being read (`LoadingMoreFooter`): one row
/// tall, and its words never under the New Task button that floats at the bottom trailing corner,
/// even as the last item of a short first page, where the list's bottom room does not lift it.
@MainActor @Suite struct LoadingMoreFooterTests {
    /// The words sit between two bands at least as wide as the button's column (its width and its
    /// margin from the screen edge), so the button's frame and the words' never meet.
    @Test func theWordsKeepClearOfTheNewTaskButton() {
        let column = NewTaskFloatingButton.size + CmuxMobileTheme.standard.metrics.sideMargin
        #expect(LoadingMoreFooter.buttonColumn >= column)
        for width in [320.0, 390.0, 440.0] {
            let wordsEnd = width - LoadingMoreFooter.buttonColumn
            let buttonStart = width - CmuxMobileTheme.standard.metrics.sideMargin - NewTaskFloatingButton.size
            #expect(wordsEnd <= buttonStart, "at \(width) pt the words reach \(wordsEnd), the button starts at \(buttonStart)")
        }
    }

    /// On the narrowest phone, at the default and at the largest non-accessibility text size, the
    /// footer stays one row tall (the words never wrap into a second line that would move the list).
    @Test(arguments: [DynamicTypeSize.large, .xxxLarge])
    func theFooterIsOneRowTallOnTheNarrowestPhone(size: DynamicTypeSize) {
        let host = UIHostingController(rootView: LoadingMoreFooter().environment(\.dynamicTypeSize, size))
        let fitted = host.sizeThatFits(in: CGSize(width: 320, height: CGFloat.greatestFiniteMagnitude))
        #expect(fitted.height <= WorkspaceRow.minHeight - 20 + 0.5, "\(size): \(fitted.height) pt")
    }
}
#endif
