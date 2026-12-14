#if os(iOS)
import CmuxMobileModel
import CmuxMobileTerminal
import CmuxMobileWorkspaces
import Foundation
import SwiftUI
import Testing
@testable import CmuxMobileShell

/// Pair runs, 2026-12-14: the first `kill -9` of the Mac's terminal daemon gave the terminal on
/// screen another surface ("terminal term_769c… is now surface 6428", it was 7). A tab's id is
/// its surface's number, so the page under `s7` was let go and `s6428` got a page and an attach of
/// its own: the terminal hid, the key row said Show Keyboard, and 22 of 50 keys typed on a
/// hardware keyboard reached nothing. The same terminal keeps its page: host, composer, draft.
@MainActor @Suite(.serialized) struct TerminalSameTerminalTests {
    typealias Takeover = TerminalNewTabTakeoverTests

    struct Rig {
        let content: GhosttyTerminalTabContent
        let mac: Takeover.Mac
        let drafts: ComposerDraftStore
        /// The workspace as the Mac listed it before its daemon restarted, and after.
        let before: Workspace
        let after: Workspace
        let old: WorkspaceTab
        let new: WorkspaceTab
    }

    static func rig() throws -> Rig {
        let content = GhosttyTerminalTabContent()
        content.frameStore = nil
        let drafts = ComposerDraftStore(url: nil)
        content.drafts = drafts
        content.accountUserIDProvider = { "acct-same-terminal" }
        let mac = Takeover.Mac()
        content.sessionProvider = { _, _ in
            let session = Takeover.MacTerminal()
            mac.made.append(session)
            return session
        }
        content.hasLiveSession = { _, _ in true }
        var before = try #require(AppStore.mock().workspaces.first { !$0.macID.isEmpty })
        var old = WorkspaceTab(id: "s7", kind: .terminal, title: "zsh")
        old.terminalID = "term_769c"
        var new = WorkspaceTab(id: "s6428", kind: .terminal, title: "zsh")
        new.terminalID = "term_769c"
        before.tabs = [old]
        var after = before
        after.tabs = [new]
        return Rig(content: content, mac: mac, drafts: drafts, before: before, after: after, old: old, new: new)
    }

    @Test func aTerminalListedUnderAnotherTabKeepsItsPageAndAttachesOnce() throws {
        let rig = try Self.rig()
        defer { rig.content.reset() }
        Takeover.show(rig.content, rig.old, in: rig.before)
        let page = try #require(rig.content.shownModel(forTabID: rig.old.id))
        #expect(rig.mac.made.count == 1)
        page.composerText = "git status && make te"

        // The Mac's daemon restarted: the same terminal, surface 6428 now.
        rig.content.sameTerminal(from: rig.old.id, to: rig.new, in: rig.after)
        #expect(rig.content.shownModel(forTabID: rig.new.id) === page, "the page on screen is not the new tab's")
        #expect(rig.content.model(forTabID: rig.new.id) === page, "the new tab's host is not the page's")
        #expect(rig.content.shownModel(forTabID: rig.old.id) == nil)
        #expect(rig.content.model(forTabID: rig.old.id) == nil)

        // The tab's page is asked for under its new id, as the tabs screen does next.
        Takeover.show(rig.content, rig.new, in: rig.after)
        rig.content.liveDataChanged()
        #expect(rig.content.shownModel(forTabID: rig.new.id) === page, "the page was built again")
        #expect(rig.mac.made.count == 1, "the same terminal was attached \(rig.mac.made.count) times")
        #expect(rig.mac.made.first?.stops == 0, "the page's session was stopped")
        #expect(page.composerText == "git status && make te")
    }

    @Test func theDraftIsKeptUnderTheNewTab() throws {
        let rig = try Self.rig()
        defer { rig.content.reset() }
        Takeover.show(rig.content, rig.old, in: rig.before)
        let page = try #require(rig.content.shownModel(forTabID: rig.old.id))
        page.composerText = "half a command"
        let mac = rig.before.macID

        rig.content.sameTerminal(from: rig.old.id, to: rig.new, in: rig.after)
        #expect(rig.drafts.text(for: ComposerDraftStore.key(macID: mac, tabID: rig.new.id)) == "half a command")
        #expect(rig.content.unsentText(for: rig.new.id) == "half a command")
        // What is typed from now on is kept under the new tab too.
        page.composerText = "half a command, and more"
        #expect(rig.drafts.text(for: ComposerDraftStore.key(macID: mac, tabID: rig.new.id)) == "half a command, and more")
        #expect((rig.drafts.text(for: ComposerDraftStore.key(macID: mac, tabID: rig.old.id)) ?? "").isEmpty)
    }

    /// The Mac says the old surface closed, or its grace runs out: the page it had is the new tab's.
    @Test func lettingTheOldTabGoLaterLeavesThePage() throws {
        let rig = try Self.rig()
        defer { rig.content.reset() }
        Takeover.show(rig.content, rig.old, in: rig.before)
        let page = try #require(rig.content.shownModel(forTabID: rig.old.id))
        page.composerText = "kept"
        rig.content.sameTerminal(from: rig.old.id, to: rig.new, in: rig.after)

        rig.content.tabClosed(rig.old.id)
        #expect(rig.content.shownModel(forTabID: rig.new.id) === page, "letting the old tab go took the page")
        #expect(rig.content.model(forTabID: rig.new.id) === page)
        #expect(rig.mac.made.first?.stops == 0, "letting the old tab go stopped the terminal's session")
        #expect(rig.drafts.text(for: ComposerDraftStore.key(macID: rig.before.macID, tabID: rig.new.id)) == "kept")
    }

    /// The list showed the new tab's card first (its own host and attach): the page on screen stays,
    /// and the card's session, which no page started, is let go.
    @Test func aCardPreparedForTheNewTabFirstGivesWayToThePage() throws {
        let rig = try Self.rig()
        defer { rig.content.reset() }
        Takeover.show(rig.content, rig.old, in: rig.before)
        let page = try #require(rig.content.shownModel(forTabID: rig.old.id))
        rig.content.prepareCard(for: rig.new, in: rig.after)
        #expect(rig.mac.made.count == 2)

        rig.content.sameTerminal(from: rig.old.id, to: rig.new, in: rig.after)
        #expect(rig.content.shownModel(forTabID: rig.new.id) === page)
        #expect(rig.content.model(forTabID: rig.new.id) === page)
        #expect(rig.mac.made.first?.stops == 0, "the page's session was stopped")
        #expect(rig.mac.made.last?.stops == 1, "the card's session was kept")
    }

    /// A tab that only waits for its Mac (no session of the terminal) has nothing to carry over.
    @Test func aPageStillWaitingForItsMacIsLeftAlone() throws {
        let rig = try Self.rig()
        defer { rig.content.reset() }
        rig.content.sessionProvider = { _, _ in nil }
        rig.content.hasLiveSession = { _, _ in false }
        Takeover.show(rig.content, rig.old, in: rig.before)
        let waiting = try #require(rig.content.shownModel(forTabID: rig.old.id))
        rig.content.sameTerminal(from: rig.old.id, to: rig.new, in: rig.after)
        #expect(rig.content.shownModel(forTabID: rig.old.id) === waiting)
        #expect(rig.content.model(forTabID: rig.new.id) == nil)
    }
}
#endif
