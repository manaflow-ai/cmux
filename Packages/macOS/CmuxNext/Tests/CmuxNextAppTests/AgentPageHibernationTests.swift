import CmuxNextActions
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextBridge
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextHibernation
import CmuxNextPages
import CmuxNextSettings
import AppKit
import CmuxNextTestSupport
import Foundation
import Testing

/// cx-x15rz: each agent chat tab's page is a web view with its own web content process (about
/// 75 MB). A hidden chat that is idle (or archived) lets its page go and keeps its tab: showing the
/// tab again builds a new page on the same session, which acpmux replays, with what the page held.
/// A chat that works (acpmux's turn state, its subagents and commands) and a New Tab page keep
/// their page (Leo, 2026-11-14: "if it's working then you can try to optimize but thats it").
@MainActor @Suite(.serialized, .closesItsWindows)
struct AgentPageHibernationTests {
    static let thisMac = "install:agent-page-hibernation-test"

    /// The store as the App holds it: tab records in a tree, pages on a page that never loads
    /// (a loopback port nobody serves) and the mock acpmux host.
    final class Rig {
        let tabs: AgentTabStore
        let hibernation: AgentPageHibernation
        var records: [String: AgentSessionRef] = [:]
        let turns = AgentTurnStateStore()
        var displaced: [String] = []
        /// The tabs the panes draw (`TabContentCache.isRendering`).
        var rendering: Set<String> = []
        /// The window a page draws in while its pane shows it.
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: true)
        var elapsed: Duration = .zero
        let start = ContinuousClock.now

        init() {
            tabs = AgentTabStore(build: nil, registry: ActionRegistry(),
                                 environment: [AgentPaneSource.devURLVariable: "http://127.0.0.1:9/"], showcase: true)
            tabs.localHost = AgentPageHibernationTests.thisMac
            turns.localHost = AgentPageHibernationTests.thisMac
            turns.watching = true
            let tree = DaemonStore()
            hibernation = AgentPageHibernation(tabs: { [tabs] in tabs })
            tabs.lookupScoped = { [unowned self] key in self.records[key.key].map { ($0, tree) } }
            hibernation.chat = { [unowned self] key in self.records[key] }
            hibernation.turns = turns
            hibernation.turnsWatched = { [unowned self] in self.turns.watching }
            hibernation.followTurns(turns)
            hibernation.displace = { [unowned self] key in self.displaced.append(key) }
            hibernation.now = { [unowned self] in self.start + self.elapsed }
        }

        /// A chat of this Mac on `session`, shown in a pane, then hidden as a pane switches away:
        /// the presentation change comes while the page is still in the window, and the pane
        /// takes it out after.
        func hiddenChat(_ key: String, session: String) throws -> AgentPaneView {
            records[key] = AgentSessionRef(host: AgentPageHibernationTests.thisMac, hostName: "This Mac", session: session, harness: "claude")
            let view = try #require(tabs.view(for: key), "no page for \(key)")
            window.contentView?.addSubview(view)
            rendering.insert(key)
            hibernation.sync { self.rendering.contains($0) }
            rendering.remove(key)
            hibernation.sync { self.rendering.contains($0) }
            view.removeFromSuperview()
            return view
        }

        func advance(minutes: Double) {
            elapsed += .seconds(minutes * 60)
            hibernation.replan()
        }

        /// Waits for a release in flight (it first asks the page for its frame, for up to 2 s).
        func settle(until done: () -> Bool) async {
            let deadline = ContinuousClock.now + .seconds(5)
            while !done(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(20)) }
        }
    }

    @MainActor final class Asked { var count = 0 }

    @Test func aChatHiddenPastTheThresholdLetsItsPageGoAndShowsTheSameChatAgain() async throws {
        let rig = Rig()
        defer { rig.window.closeAfterTest() }
        rig.hibernation.update(setting: BrowserHibernationSetting(mode: .moderate), pressure: .normal)
        let page = try rig.hiddenChat("tab_quiet", session: "s-quiet")
        let busy = try rig.hiddenChat("tab_busy", session: "s-busy")
        rig.turns.setState(.working, session: "s-busy")

        // A hidden idle chat waits its idle release (sooner than moderate's half hour). At half of it both pages stay.
        rig.advance(minutes: HiddenChatPages<AgentPageHibernation>.idleRelease / 120)
        await rig.settle { false }
        #expect(rig.tabs.existingView("tab_quiet") === page)

        rig.advance(minutes: 31)
        await rig.settle { rig.tabs.existingView("tab_quiet") == nil }
        #expect(rig.tabs.existingView("tab_quiet") == nil, "the hidden chat kept its page")
        #expect(rig.displaced == ["tab_quiet"], "the pane still holding the page was not told")
        #expect(rig.tabs.existingView("tab_busy") === busy, "a chat whose agent works keeps its page")
        #expect(rig.hibernation.keepsPage("tab_busy") == .agentBusy)

        // Shown again: a new page on the same chat.
        #expect(rig.tabs.session(of: "tab_quiet") == "s-quiet")
        let rebuilt = try #require(rig.tabs.view(for: "tab_quiet"))
        #expect(rebuilt !== page)
        #expect(rebuilt.model.sessionId == "s-quiet")
    }

    @Test func memoryPressureReleasesAtOnceAndHibernationOffStillLetsAnIdleChatGo() async throws {
        let rig = Rig()
        defer { rig.window.closeAfterTest() }
        // `browser.hibernation` off is about browser tabs: an idle hidden chat still gives its page back.
        rig.hibernation.update(setting: BrowserHibernationSetting(mode: .off), pressure: .normal)
        _ = try rig.hiddenChat("tab_off", session: "s-off")
        rig.advance(minutes: HiddenChatPages<AgentPageHibernation>.idleRelease / 60)
        await rig.settle { rig.tabs.existingView("tab_off") == nil }
        #expect(rig.tabs.existingView("tab_off") == nil, "hibernation off kept an idle hidden chat's page")

        // Critical pressure: due right away, past the short wait for the composer's last keystrokes.
        rig.hibernation.update(setting: BrowserHibernationSetting(mode: .moderate), pressure: .critical)
        let page = try rig.hiddenChat("tab_pressed", session: "s-pressed")
        #expect(rig.tabs.existingView("tab_pressed") === page, "released before the composer's last keystrokes reached acpmux")
        rig.advance(minutes: 0.5)
        await rig.settle { rig.tabs.existingView("tab_pressed") == nil }
        #expect(rig.tabs.existingView("tab_pressed") == nil, "critical pressure kept a hidden chat's page")
    }

    /// A single hidden chat: no later hide, turn or setting change replans for it, so its page
    /// goes only if its own hide armed the deadline (the hide comes while it is still in the window).
    @Test func aLoneHiddenChatGoesOnItsOwnDeadline() async throws {
        let rig = Rig()
        defer { rig.window.closeAfterTest() }
        rig.hibernation.update(setting: BrowserHibernationSetting(mode: .moderate), pressure: .critical)
        _ = try rig.hiddenChat("tab_alone", session: "s-alone")
        #expect(rig.hibernation.hasDeadline, "the hide armed no deadline")
        // Critical pressure: due after the composer's short wait, with no call to replan.
        rig.elapsed += .seconds(AgentPageHibernation.minimumHidden)
        let deadline = ContinuousClock.now + .seconds(AgentPageHibernation.minimumHidden + 5)
        while rig.tabs.existingView("tab_alone") != nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(rig.tabs.existingView("tab_alone") == nil, "a lone hidden chat kept its page")
    }

    /// A woken chat comes back as it was left: what its page held that acpmux does not (the
    /// composer's attachments, shell mode's unrun command, where the transcript rested) reaches
    /// the page built when it shows again, once.
    @Test func aWokenChatComesBackAsItWasLeft() async throws {
        let rig = Rig()
        defer { rig.window.closeAfterTest() }
        let left = AgentPaneWakeState(
            attachments: [AgentPaneWakeState.Attachment(id: "a1", kind: "image", name: "shot.png", mimeType: "image/png", size: 4, data: "iVBO")],
            shell: true, shellText: "git status", scrollAnchor: AgentPaneScrollAnchor(rowId: "row-12", offset: 40))
        let asked = Asked()
        rig.hibernation.wakeState = { _ in
            asked.count += 1
            return left
        }
        rig.hibernation.update(setting: BrowserHibernationSetting(mode: .moderate), pressure: .normal)
        let page = try rig.hiddenChat("tab_left", session: "s-left")
        rig.advance(minutes: 61)
        await rig.settle { rig.tabs.existingView("tab_left") == nil }
        #expect(rig.tabs.existingView("tab_left") == nil, "the hidden chat kept its page")
        #expect(asked.count == 1, "the page was not asked what it held before it let go")

        let rebuilt = try #require(rig.tabs.view(for: "tab_left"))
        #expect(rebuilt !== page)
        let reply = await rebuilt.model.respond(to: AgentPaneRequest(body: ["method": "ready"]))
        let handshake = try #require(reply["value"] as? [String: Any], "\(reply)")
        let wake = try #require(handshake["wake"] as? [String: Any], "the woken page's handshake lost what it held: \(handshake)")
        let attachments = try #require(wake["attachments"] as? [[String: Any]])
        #expect(attachments.map { $0["name"] as? String } == ["shot.png"])
        #expect(attachments.first?["data"] as? String == "iVBO")
        #expect(wake["shell"] as? Bool == true)
        #expect(wake["shellText"] as? String == "git status")
        let anchor = try #require(wake["scrollAnchor"] as? [String: Any])
        #expect(anchor["rowId"] as? String == "row-12")
        #expect(anchor["offset"] as? Double == 40)

        // Handed out once: a reload of the woken page starts from acpmux alone.
        let again = await rebuilt.model.respond(to: AgentPaneRequest(body: ["method": "ready"]))
        #expect((again["value"] as? [String: Any])?["wake"] == nil)
    }

    /// No `browser.hibernation` in cmux.json: a chat that is not drawn and is idle gives back its page
    /// after the idle wait (at once past the composer's short wait under critical pressure), with no setting
    /// (Leo, 2026-11-14: "if something isn't drawn/is completely proven idle then dont bother taking memory").
    @Test(arguments: [MemoryPressureLevel.normal, .critical])
    func theDefaultLetsAHiddenIdleChatGo(_ pressure: MemoryPressureLevel) async throws {
        let rig = Rig()
        defer { rig.window.closeAfterTest() }
        rig.hibernation.update(setting: .fallback, pressure: pressure)
        let page = try rig.hiddenChat("tab_default", session: "s-default")
        #expect(rig.hibernation.hasDeadline, "the hide armed no deadline")
        rig.advance(minutes: (AgentPageHibernation.minimumHidden - 1) / 60)
        await rig.settle { false }
        #expect(rig.tabs.existingView("tab_default") === page, "released before the composer's last keystrokes reached acpmux")

        rig.advance(minutes: HiddenChatPages<AgentPageHibernation>.idleRelease / 60)
        await rig.settle { rig.tabs.existingView("tab_default") == nil }
        #expect(rig.tabs.existingView("tab_default") == nil, "a hidden idle chat kept its page by default")
        #expect(rig.displaced == ["tab_default"])
        #expect(rig.tabs.session(of: "tab_default") == "s-default", "the released chat's tab lost its session")
    }

    /// An archived chat's hidden page goes at once, with no clock moving: the archive tag acpmux pushes
    /// replans it (Leo, 2026-11-14: "archived chats (ok well THOSE should defo release ram)").
    @Test func anArchivedChatLetsItsPageGoAtOnce() async throws {
        let rig = Rig()
        defer { rig.window.closeAfterTest() }
        rig.hibernation.update(setting: .fallback, pressure: .normal)
        let archived = try rig.hiddenChat("tab_archived", session: "s-archived")
        let other = try rig.hiddenChat("tab_other", session: "s-other")
        await rig.settle { false }
        #expect(rig.tabs.existingView("tab_archived") === archived)

        rig.turns.apply(session: "s-archived", state: nil, lastMessage: nil, muted: false, title: nil, detail: AgentChatDetail(archived: true))
        await rig.settle { rig.tabs.existingView("tab_archived") == nil }
        #expect(rig.tabs.existingView("tab_archived") == nil, "an archived hidden chat kept its page")
        #expect(rig.tabs.existingView("tab_other") === other, "a chat that is not archived went before its idle wait")
    }

    /// A hidden chat that works keeps its page: its turn runs, it waits on a permission or question, or a
    /// subagent or background command of it runs. Once nothing of it runs, it goes with no other call.
    @Test(arguments: ["turn", "permission", "subagent", "command"])
    func aHiddenWorkingChatKeepsItsPage(_ work: String) async throws {
        let rig = Rig()
        defer { rig.window.closeAfterTest() }
        rig.hibernation.update(setting: .fallback, pressure: .critical)
        let session = "s-\(work)"
        let state: AgentTurnState? = work == "turn" ? .working : work == "permission" ? .needsInput : nil
        let detail = AgentChatDetail(subagentsRunning: work == "subagent" ? 1 : 0, commandsRunning: work == "command" ? 1 : 0)
        rig.turns.apply(session: session, state: state, lastMessage: nil, muted: false, title: nil, detail: detail)
        let page = try rig.hiddenChat("tab_\(work)", session: session)
        rig.advance(minutes: 120)
        await rig.settle { false }
        #expect(rig.tabs.existingView("tab_\(work)") === page, "a working chat (\(work)) let its page go")
        #expect(rig.hibernation.keepsPage("tab_\(work)") == .agentBusy)

        rig.turns.apply(session: session, state: .done, lastMessage: nil, muted: false, title: nil, detail: AgentChatDetail(model: "m"))
        await rig.settle { rig.tabs.existingView("tab_\(work)") == nil }
        #expect(rig.tabs.existingView("tab_\(work)") == nil, "a chat whose work ended kept its page")
    }

    /// Hidden working chats keep their pages only up to the cap, the most recently seen (Leo, 2026-11-30: "there may
    /// well be hundreds of chats. we need to cap a few dozen based off recency"): an older working chat lets its page go.
    @Test func hiddenWorkingChatsPastTheCapLetTheOldestPagesGo() async throws {
        let rig = Rig()
        defer { rig.window.closeAfterTest() }
        rig.hibernation.update(setting: .fallback, pressure: .normal)
        rig.hibernation.pages.busyCap = 2
        var pages: [String: AgentPaneView] = [:]
        for index in 0..<4 {
            rig.turns.apply(session: "s-work\(index)", state: .working, lastMessage: nil, muted: false, title: nil, detail: AgentChatDetail())
            pages["tab_work\(index)"] = try rig.hiddenChat("tab_work\(index)", session: "s-work\(index)")
            rig.elapsed += .seconds(1)
        }
        rig.advance(minutes: 2)
        await rig.settle { rig.tabs.existingView("tab_work0") == nil && rig.tabs.existingView("tab_work1") == nil }
        #expect(rig.tabs.existingView("tab_work0") == nil, "the oldest hidden working chat past the cap kept its page")
        #expect(rig.tabs.existingView("tab_work1") == nil, "a hidden working chat past the cap kept its page")
        #expect(rig.tabs.existingView("tab_work2") === pages["tab_work2"], "a recent working chat within the cap let its page go")
        #expect(rig.tabs.existingView("tab_work3") === pages["tab_work3"], "the newest working chat let its page go")
        #expect(rig.hibernation.keepsPage("tab_work3") == .agentBusy)
        #expect(HiddenChatPages<AgentPageHibernation>.busyHiddenCap == 12, "Leo: no more than a dozen or so")
    }

    /// An idle release loses nothing typed: the draft's chips, the shell command and the scroll place
    /// come back to the page built on reopen (the draft's text the page settles into acpmux before it
    /// answers, and acpmux replays it), and a page holding an unsaved send or edit stays until it is saved.
    @Test func aReleasedIdleChatReopensWithItsDraftAndScrollPlace() async throws {
        let rig = Rig()
        defer { rig.window.closeAfterTest() }
        let left = AgentPaneWakeState(
            attachments: [AgentPaneWakeState.Attachment(id: "d1", kind: "text", name: "notes.txt", mimeType: "text/plain", size: 5, text: "draft")],
            shell: true, shellText: "make test", scrollAnchor: AgentPaneScrollAnchor(rowId: "row-7", offset: 12))
        let unsaved = Asked()
        rig.hibernation.wakeState = { _ in
            unsaved.count += 1
            // First asked: an unsaved send is still going out. Then it is saved.
            return unsaved.count == 1 ? AgentPaneWakeState(holdsEdits: true) : left
        }
        rig.hibernation.update(setting: .fallback, pressure: .normal)
        let page = try rig.hiddenChat("tab_draft", session: "s-draft")
        rig.advance(minutes: HiddenChatPages<AgentPageHibernation>.idleRelease / 60 + 0.1)
        await rig.settle { unsaved.count > 0 }
        await rig.settle { rig.hibernation.hasDeadline }
        #expect(rig.tabs.existingView("tab_draft") === page, "a page holding an unsaved send was let go")

        rig.advance(minutes: AgentPageHibernation.keptRecheck / 60 + 0.1)
        await rig.settle { rig.tabs.existingView("tab_draft") == nil }
        #expect(rig.tabs.existingView("tab_draft") == nil, "the idle chat kept its page once its send was saved")

        let rebuilt = try #require(rig.tabs.view(for: "tab_draft"))
        #expect(rebuilt !== page)
        #expect(rebuilt.model.sessionId == "s-draft")
        let reply = await rebuilt.model.respond(to: AgentPaneRequest(body: ["method": "ready"]))
        let handshake = try #require(reply["value"] as? [String: Any], "\(reply)")
        let wake = try #require(handshake["wake"] as? [String: Any], "the reopened page lost its draft and place: \(handshake)")
        #expect((wake["attachments"] as? [[String: Any]])?.map { $0["name"] as? String } == ["notes.txt"])
        #expect(wake["shellText"] as? String == "make test")
        let anchor = try #require(wake["scrollAnchor"] as? [String: Any])
        #expect(anchor["rowId"] as? String == "row-7")
        #expect(anchor["offset"] as? Double == 12)
    }

    /// A hidden chat whose page crashed shows no notice: it owes a retry for when it is shown
    /// (AgentPageCrashRetry; Leo, 2026-11-01: "why doens't it just retry on its own"). The pane,
    /// not the page host, decides (`reloadsAfterCrash` stays off).
    @Test func aHiddenCrashedChatRetriesWhenShown() throws {
        let rig = Rig()
        defer { rig.window.closeAfterTest() }
        let view = try rig.hiddenChat("tab_crash", session: "s-crash")
        if let page = view.page { #expect(!page.reloadsAfterCrash, "the page host reloads a crashed chat itself") }
        view.webContentProcessDidTerminate()
        #expect(view.crashNotice == nil, "a crashed chat showed the notice instead of retrying")
        #expect(view.crashRetry.owed, "a hidden crashed chat owes no retry")
    }

    /// Even with a timeout written, a chat that kept crashing keeps its page and notice: a release
    /// would build it again when shown, a reload the person did not ask for.
    @Test func aCrashedChatIsNeverReleased() async throws {
        let rig = Rig()
        defer { rig.window.closeAfterTest() }
        rig.hibernation.update(setting: BrowserHibernationSetting(mode: .moderate), pressure: .critical)
        let view = try rig.hiddenChat("tab_crashed", session: "s-crashed")
        // The injected end ends no real process: a document that finishes loading after it shows
        // the page lives and takes the notice away (pageLoadedAgain), so the load finishes first.
        if let page = view.page { await page.waitUntilLoaded() } else { await rig.settle { !view.webView.isLoading } }
        for _ in 0..<AgentPageCrashBudget.limit { _ = view.crashRetry.budget.ended(at: Date()) }
        view.webContentProcessDidTerminate()
        #expect(view.crashNotice != nil, "a chat that kept crashing showed no notice")
        rig.advance(minutes: 61)
        await rig.settle { rig.tabs.existingView("tab_crashed") == nil }
        #expect(rig.tabs.existingView("tab_crashed") === view, "a crashed chat was released and rebuilt")
        #expect(rig.hibernation.keepsPage("tab_crashed") == .unsupported)
    }

    /// A page holding prompts for a folder trust answer (webviews trustHeld.ts) keeps its page:
    /// each prompt's gesture ticket lives with it, and letting it go lost them (Leo 2026-10-21 P0).
    @Test func aChatHoldingPromptsForATrustAnswerKeepsItsPage() async throws {
        let rig = Rig()
        defer { rig.window.closeAfterTest() }
        let asked = Asked()
        rig.hibernation.wakeState = { _ in
            asked.count += 1
            return AgentPaneWakeState(holdsPrompts: true)
        }
        rig.hibernation.update(setting: BrowserHibernationSetting(mode: .moderate), pressure: .normal)
        let page = try rig.hiddenChat("tab_held", session: "s-held")
        rig.advance(minutes: 61)
        await rig.settle { asked.count > 0 }
        await rig.settle { false }
        #expect(asked.count > 0, "the page was never asked what it held")
        #expect(rig.tabs.existingView("tab_held") === page, "a page holding prompts for a trust answer was let go")
    }

    /// A page kept because it held prompts is asked again later, on its own deadline: with nothing
    /// else due, no other event would plan again (cmux#32277).
    @Test func aPageKeptForHeldPromptsIsAskedAgainOnItsOwnDeadline() async throws {
        let rig = Rig()
        defer { rig.window.closeAfterTest() }
        let asked = Asked()
        rig.hibernation.wakeState = { _ in
            asked.count += 1
            return AgentPaneWakeState(holdsPrompts: asked.count == 1)
        }
        rig.hibernation.update(setting: BrowserHibernationSetting(mode: .moderate), pressure: .normal)
        _ = try rig.hiddenChat("tab_held_once", session: "s-held-once")
        rig.advance(minutes: 61)
        await rig.settle { asked.count > 0 }
        await rig.settle { rig.hibernation.hasDeadline }
        #expect(rig.hibernation.hasDeadline, "a page kept for held prompts armed no retry")
        // The prompts went: the retry, not another hide or turn, lets the page go.
        rig.elapsed += .seconds(AgentPageHibernation.keptRecheck)
        let deadline = ContinuousClock.now + .seconds(AgentPageHibernation.keptRecheck + 5)
        while rig.tabs.existingView("tab_held_once") != nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(asked.count >= 2, "the kept page was never asked again")
        #expect(rig.tabs.existingView("tab_held_once") == nil, "the page stayed after it no longer held prompts")
    }

    /// A wake state that only says the page holds prompts is not empty: nothing would keep it.
    @Test func aWakeStateHoldingPromptsIsNotEmpty() {
        #expect(!AgentPaneWakeState(holdsPrompts: true).isEmpty)
        #expect(AgentPaneWakeState(holdsPrompts: false).isEmpty)
    }

    /// With the acpmux turn watch down no chat's turn is known: every chat counts as busy and
    /// keeps its page until the watch is back.
    @Test func withTheTurnWatchDownEveryChatKeepsItsPage() async throws {
        let rig = Rig()
        defer { rig.window.closeAfterTest() }
        rig.turns.watching = false
        rig.hibernation.update(setting: BrowserHibernationSetting(mode: .moderate), pressure: .normal)
        let page = try rig.hiddenChat("tab_unknown", session: "s-unknown")
        rig.advance(minutes: 61)
        await rig.settle { false }
        #expect(rig.tabs.existingView("tab_unknown") === page, "a chat whose turn nobody knows let its page go")
        #expect(rig.hibernation.keepsPage("tab_unknown") == .agentTurnsUnknown)

        // The watch is back and the chat idle: its overdue page goes without another hide.
        rig.turns.watching = true
        await rig.settle { rig.tabs.existingView("tab_unknown") == nil }
        #expect(rig.tabs.existingView("tab_unknown") == nil, "the watch came back and the idle chat kept its page")
    }
}
