#if os(iOS)
import Testing
@testable import CmuxMobileWorkspaces

/// A workspace group header's VoiceOver value: a collapsed group of one is "1 workspace".
@Suite struct GroupHeaderStateValueTests {
    @Test func collapsedCountsUseTheSingularForOne() {
        #expect(GroupHeaderLabel.stateValue(collapsed: true, count: 1) == "Collapsed, 1 workspace")
        #expect(GroupHeaderLabel.stateValue(collapsed: true, count: 4) == "Collapsed, 4 workspaces")
        #expect(GroupHeaderLabel.stateValue(collapsed: false, count: 4) == "Expanded")
    }
}
#endif
