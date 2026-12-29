import AppKit
@testable import CmuxNextTerminal
import CmuxNextTerminalFind
import Testing

@MainActor
struct TerminalFindBarViewCacheTests {
    @Test func skipsRedundantPillMutationsWhenControllerStateUnchanged() {
        let controller = TerminalFindController()
        let bar = TerminalFindBarView(find: controller)
        #expect(bar.renderApplyCount == 1)

        bar.update()
        #expect(bar.renderApplyCount == 1)

        bar.update()
        #expect(bar.renderApplyCount == 1)

        controller.updateQuery("needle")
        bar.update()
        #expect(bar.renderApplyCount == 2)

        bar.update()
        #expect(bar.renderApplyCount == 2)

        controller.setOption(\.caseSensitive, true)
        bar.update()
        #expect(bar.renderApplyCount == 3)

        bar.update()
        #expect(bar.renderApplyCount == 3)
    }
}
