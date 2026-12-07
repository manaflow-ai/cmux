import CmuxNextAgentPane
import Foundation
import Testing

/// A sidebar row reads a subagent pane's tab through the tab title rule, which reads its name alone: a name that
/// changes names its tab, and a write that leaves the name as it was (the same name, or only the ink, the mark or
/// the state, which the tab strip reads) names nothing.
@MainActor @Suite struct SubagentTabTitlesRowChangesTests {
    @Test func aNameShownNamesItsTabAndTheSameNameAgainNothing() {
        let probe = RowChangesProbe(), titles = SubagentTabTitles(rows: probe.rows)
        #expect(probe.took { titles.show("Explore the store", inTab: "tab-1", tone: 1) } == ["tab:tab-1"])
        #expect(probe.took { titles.show("Explore the store", inTab: "tab-1", tone: 1) }.isEmpty)
        #expect(probe.took { titles.show("Write the tests", inTab: "tab-1", tone: 1) } == ["tab:tab-1"])
        #expect(probe.took { titles.show("Other", inTab: "tab-2") } == ["tab:tab-2"])
        // The pane shows its chat again.
        #expect(probe.took { titles.show(nil, inTab: "tab-1") } == ["tab:tab-1"])
        #expect(probe.took { titles.show(nil, inTab: "tab-1") }.isEmpty)
        #expect(titles.title(ofTab: "tab-1") == nil && titles.title(ofTab: "tab-2") == "Other")
    }

    /// The ink, the mark and the subagent's state change the tab's cell in the strip, not its name: no row is named.
    @Test func theInkTheMarkAndTheStateNameNoTab() {
        let probe = RowChangesProbe(), titles = SubagentTabTitles(rows: probe.rows)
        titles.show("Explore the store", inTab: "tab-1", tone: 1)
        let named = probe.took {
            titles.show("Explore the store", inTab: "tab-1", tone: 2, mark: "codex")
            titles.show("ignored while loading", inTab: "tab-1", tone: 0, keepingTitle: true)
            titles.showFacts(nil, inTab: "tab-1")
        }
        #expect(named.isEmpty)
        #expect(titles.title(ofTab: "tab-1") == "Explore the store")
        #expect(titles.icon(ofTab: "tab-1") != nil)
    }

    @Test func aNameBoundNamesItsTabAndAClosedTabsNameGoes() {
        let probe = RowChangesProbe(), titles = SubagentTabTitles(rows: probe.rows)
        titles.name("a1", of: "s-1", title: "Explore the store", tone: 1)
        #expect(probe.took { titles.bind("a1", of: "s-1", toTab: "tab-1") } == ["tab:tab-1"])
        #expect(probe.took { titles.bind("a1", of: "s-1", toTab: "tab-1") }.isEmpty)
        // A subagent with no recorded name binds none: the tab reads as before.
        #expect(probe.took { titles.bind("a2", of: "s-1", toTab: "tab-2") }.isEmpty)
        // tab-1 closed: its name goes with the next bind.
        #expect(probe.took { titles.bind("a2", of: "s-1", toTab: "tab-2") { $0 != "tab-1" } } == ["tab:tab-1"])
        #expect(titles.title(ofTab: "tab-1") == nil)
    }
}
