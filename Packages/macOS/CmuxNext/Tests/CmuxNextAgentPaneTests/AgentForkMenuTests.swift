import AppKit
import CmuxNextActions
import Testing
@testable import CmuxNextAgentPane

@MainActor @Suite struct AgentForkMenuTests {
    @Test func rightClickForksImmediatelyWithoutForkToSubmenu() throws {
        var forked: [Int] = []
        let menu = NSMenu()
        AgentPaneContextMenu.rebuild(menu, target: .init(text: "Hello", forkSeq: 42, sideChat: true), devTools: false,
            actions: .init(copy: { _ in }, fork: { forked.append($0) }, page: { _, _ in }))
        let primary = try #require(menu.items.first { $0.title == AgentPaneMenuStrings.forkFromHere })
        #expect(primary.submenu == nil)
        _ = (primary.target as? NSObject)?.perform(primary.action)
        #expect(forked == [42])
        #expect(menu.items.contains { $0.title == AgentPaneMenuStrings.openInSideChat })
        #expect(!menu.items.contains { $0.title == AgentForkMenu.title }, "10-way Fork to… submenu is removed from message right-click")
    }

    /// The tab's Fork to… menu offers the four split directions and no more (#86436): one group, each row
    /// forking its own way. The other destinations stay in the palette, so each keeps a catalog action.
    @Test func forkToOffersTheFourSplitsAndTheRestStayInThePalette() {
        var forked: [AgentForkDestination] = []
        let menu = AgentForkMenu.menu { forked.append($0) }
        #expect(menu.items.map(\.title) == ["Right", "Left", "Above", "Below"], "no separators, no other destination")
        for item in menu.items { _ = (item.target as? NSObject)?.perform(item.action) }
        #expect(forked == [.right, .left, .up, .down])
        for destination in AgentForkDestination.allCases {
            #expect(ActionCatalog.all.contains { $0.id == destination.actionID }, "\(destination) is in no palette row")
        }
    }

    /// The new destinations name a strip column or a row, never a split direction.
    @Test func columnAndRowDestinationsAreNotSplits() {
        #expect(AgentForkDestination(placement: "columnRight") == .columnRight)
        #expect(AgentForkDestination(placement: "columnLeft") == .columnLeft)
        #expect(AgentForkDestination(placement: "row") == .row)
        for destination in [AgentForkDestination.columnRight, .columnLeft, .row] {
            #expect(destination.splitDirection == nil)
        }
    }

    /// Quote in Reply on a whole message (not only on selected text): the message goes into the
    /// composer as a quote, appended to the draft (`chat.quoteReply`), never through Edit and Resend's
    /// `chat.editPrompt`, which would replace what the person typed.
    @Test func aMessageOffersQuoteInReplyWithoutASelection() throws {
        var edited: [String] = []
        var quoted: [String] = []
        let menu = NSMenu()
        AgentPaneContextMenu.rebuild(menu, target: .init(text: "Two\nlines", forkSeq: 3), devTools: false,
            actions: .init(copy: { _ in }, fork: { _ in }, edit: { edited.append($0) }, quoteReply: { quoted.append($0) }, page: { _, _ in }))
        let quote = try #require(menu.items.first { $0.title == AgentPaneMenuStrings.quoteInReply })
        _ = (quote.target as? NSObject)?.perform(quote.action)
        #expect(quoted == [AgentPaneContextMenu.quote("Two\nlines")])
        #expect(edited.isEmpty)
    }
}
