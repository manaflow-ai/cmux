import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileWorkspaces

#if os(iOS) && DEBUG
/// The compose button, closed, is the same button whatever its panel would list: a busy Mac moves
/// the recent folders and what a tap starts many times a second, and each change redrew the hidden
/// panel and the glass (most of the Workspaces page's late frames on an iPhone 17 Pro, the
/// volatility bench, 2026-12-16). Open, every value counts; the Mac it creates on always does.
@MainActor struct ComposeButtonClosedEqualityTests {
    private static let mac = MacDevice(id: "m1", name: "Studio", isOnline: true)

    private func button(open: Bool, recents: [String], tap: NewWorkspaceTap?, target: MacDevice? = mac,
                        state: ComposeOpenState, creator: WorkspaceCreator) -> WorkspaceComposeButton {
        WorkspaceComposeButton(creator: creator, openState: state, shown: open, target: target, showsMacPicker: true,
                               sameNames: MacNameDisambiguation([MacDevice]()), recents: recents, tap: tap, options: nil,
                               macs: [Self.mac], canNewGroup: false, newGroup: {}) { _, _ in }
    }

    @Test func closedIgnoresThePanelsValuesOpenComparesThem() {
        let store = AppStore.mock(tabMemory: .inMemory())
        let creator = WorkspaceCreator(store: store, backend: MockWorkspaceCreationBackend(latency: .zero))
        let state = ComposeOpenState()
        let first = NewWorkspaceTap(start: .terminal, directory: nil)
        let other = NewWorkspaceTap(start: .terminal, directory: "~/code/other")

        let closedA = button(open: false, recents: ["~/a", "~/b"], tap: first, state: state, creator: creator)
        let closedB = button(open: false, recents: ["~/b", "~/a"], tap: other, state: state, creator: creator)
        #expect(closedA == closedB)

        let openA = button(open: true, recents: ["~/a", "~/b"], tap: first, state: state, creator: creator)
        let openB = button(open: true, recents: ["~/b", "~/a"], tap: other, state: state, creator: creator)
        #expect(openA != openB)
        // Opening is a change: the button is built again with the values of then.
        #expect(closedA != openA)
        // The Mac it creates on is drawn closed too (dimmed with none).
        #expect(closedA != button(open: false, recents: ["~/a", "~/b"], tap: first, target: nil, state: state, creator: creator))
    }
}
#endif
