import AppKit
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextDesign
import CmuxNextTabs
import Testing

/// A cold New Tab key over its picture, and what ends that picture before the new tab's frame: the new tab closes, or
/// a second Cmd-T comes. While the picture shows, the tab before draws nothing (its clear areas must not show it). So
/// whatever ends the picture must give each view its drawing back. Else the tab that shows next stays clear (an empty
/// pane body), or the tab before stays clear when the person goes back to it later.
///
/// After each, at the frames that follow: the tab that the pane shows is its content, in the host, not hidden, alpha 1,
/// and in front (no drawn view of the host lies above it, and no hold keeps another one). The tab before, shown or
/// not, has alpha 1 again. The state read and why it decides the pixels: `NewTabPageAtItsFrameTests+Picture.swift`.
extension NewTabPageAtItsFrameTests {
    /// The new tab closes in its key's turn: the pane's selection goes back to the tab before, which shows again.
    @Test func aColdNewTabClosedBeforeItsFrameGivesTheTabBeforeItsDrawingBack() async throws {
        let row = "cn-page-at-frame-picture-close"
        try await Self.withAnEmptyPool(row) { services, _, pane, _ in
            defer { Self.dropPictures(services) }
            let (old, _) = try await Self.storedPictureOverATerminal(row, services, pane)
            NewTabPage.open(in: pane, seed: nil)
            let made = try #require(pane.stripModel.selectedID, "the open selected no tab")
            try #require(services.agentTabs.isNewTabPage(made.rawValue), "the open did not select its New Tab page")
            print("NEWTAB-FRAME \(row) the key's turn: \(Self.endState(pane, old: old).words)")
            pane.close([made])
            #expect(pane.stripModel.selectedID != made, "the closed tab is still the pane's selection")
            for moment in ["frame 1", "frame 2"] {
                await Self.frame(services)
                pane.view.layoutSubtreeIfNeeded()
                let state = Self.endState(pane, old: old)
                print("NEWTAB-FRAME \(row) \(moment) after the close: \(state.words)")
                #expect(pane.view.content === old, "at \(moment) after the close the pane does not show the tab before: \(state.words)")
                #expect(state.shownDrawsInFront, "at \(moment) after the close the shown tab does not draw in front: \(state.words)")
                #expect(old.alphaValue == 1, "at \(moment) after the close the tab before keeps an alpha of \(old.alphaValue): \(state.words)")
            }
        }
    }

    /// A second Cmd-T in the first one's turn: the second new tab shows at the frame; the tab before leaves with its alpha
    /// back to 1, so it draws when the person selects it again.
    @Test func aSecondColdNewTabBeforeTheFrameShowsAndTheTabBeforeKeepsItsDrawing() async throws {
        let row = "cn-page-at-frame-picture-second"
        try await Self.withAnEmptyPool(row) { services, _, pane, _ in
            defer { Self.dropPictures(services) }
            let (old, terminal) = try await Self.storedPictureOverATerminal(row, services, pane)
            NewTabPage.open(in: pane, seed: nil)
            let first = try #require(pane.stripModel.selectedID, "the first open selected no tab")
            NewTabPage.open(in: pane, seed: nil)
            let second = try #require(pane.stripModel.selectedID, "the second open selected no tab")
            try #require(second != first && services.agentTabs.isNewTabPage(second.rawValue), "the second open did not select a second New Tab page")
            print("NEWTAB-FRAME \(row) the keys' turn: \(Self.endState(pane, old: old).words)")
            for moment in ["frame 1", "frame 2"] {
                await Self.frame(services)
                pane.view.layoutSubtreeIfNeeded()
                let state = Self.endState(pane, old: old)
                print("NEWTAB-FRAME \(row) \(moment) after the second key: \(state.words)")
                let shown = pane.view.displayedAgentPaneView
                #expect(shown != nil && shown?.model.newTab != nil && pane.currentTabKey == second.rawValue,
                        "at \(moment) the pane does not show the second new tab's page: \(state.words)")
                #expect(state.shownDrawsInFront, "at \(moment) the second new tab's page does not draw in front: \(state.words)")
                #expect(old.alphaValue == 1, "at \(moment) the tab before keeps an alpha of \(old.alphaValue): \(state.words)")
            }
            // The tab before shows again with its drawing (selected again, shown at its frame).
            try await NewTabHoldMovesItsPageTests.show(terminal, in: pane, services)
            pane.view.layoutSubtreeIfNeeded()
            let state = Self.endState(pane, old: old)
            print("NEWTAB-FRAME \(row) back to the tab before: \(state.words)")
            #expect(pane.view.content === old && state.shownDrawsInFront, "the tab before, selected again, does not draw in front: \(state.words)")
        }
    }

    /// The store's answer to the new tab's creation comes before the tab's frame, and the daemon's listing of the tab
    /// after it (the order that runs on a Mac showed, with the body empty at the frame between): the tab's state moved to
    /// the daemon's id (`AgentTabs.rekey`, what the answer does), which the store does not list yet, while the pane still
    /// lists the stand-in. The answer here is the product's own call with an id the daemon never lists, made in the key's
    /// turn. The suite has no way to hold the daemon's own answer, so the row checks the state it made in that turn, and
    /// checks the page under that id at frame 1 only while the daemon's answer has not come; the line says which ran.
    /// When the daemon's answer came first, the row still checks the body at every frame (the rule a person sees).
    ///
    /// At the key's turn and at every scheduler frame until the pane shows the page under the daemon's own id (at most
    /// ``answeredFrames``): the New Tab page or its picture is in front at the page's place, the tab before draws nothing,
    /// and the body is never empty.
    @Test func aColdNewTabAnsweredBeforeItsTabIsListedNeverShowsAnEmptyBody() async throws {
        let row = "cn-page-at-frame-picture-answered"
        try await Self.withAnEmptyPool(row) { services, _, pane, _ in
            defer { Self.dropPictures(services) }
            let (old, _) = try await Self.storedPictureOverATerminal(row, services, pane)
            let area = Self.pageArea(pane, size: pane.view.contentHost.bounds.size), had = Set(pane.stripModel.tabs.map(\.id.rawValue))
            NewTabPage.open(in: pane, seed: nil)
            let made = try #require(pane.stripModel.selectedID?.rawValue, "the open selected no tab")
            try #require(services.agentTabs.isNewTabPage(made) && !had.contains(made), "the open did not select a new New Tab page")
            let tabs = services.agentTabs, machine = pane.daemon.machineID, answered = "tab_newtab_answered_\(UUID().uuidString.prefix(8))"
            let injected = AgentTabKey(machine: machine, key: answered)
            tabs.rekey(made, to: answered, machine: machine)
            defer { Self.forgetAnswer(made, answered, machine: machine, in: tabs) }
            // The same main-actor turn as the key: no answer of the daemon has run yet.
            try #require(tabs.resolve(made, machine: machine) == answered && pane.pane.tabs.contains { $0.id == made } && !pane.pane.tabs.contains { $0.id == answered }
                         && tabs.views[injected] == nil && tabs.isNewTabPage(made), "setup: the answer did not leave the tab under an unlisted id with no page")
            var faults: [String] = [], last = ""
            func look(_ moment: String) {
                pane.view.layoutSubtreeIfNeeded()
                let page = pane.view.displayedAgentPaneView.flatMap { $0.model.newTab != nil ? $0 : nil }
                let state = Self.pictureFrameState(pane, old: old, page: page, had: had, area: area)
                let body = pane.view.contentHost.subviews.filter { !$0.isHidden && $0.alphaValue > 0 }
                let words = "\(state.words); the store lists the shown tab \(pane.pane.tabs.contains { $0.id == pane.currentTabKey })"
                if words != last { print("NEWTAB-FRAME \(row) \(moment): \(words)"); last = words }
                if body.isEmpty { faults.append("\(moment): the body is empty: \(words)") }
                if state.oldInFront || !state.newTabInFront { faults.append("\(moment): neither the New Tab page nor its picture in front: \(words)") }
                if Self.draws(old) { faults.append("\(moment): the tab before draws: \(words)") }
            }
            look("the key's turn")
            await Self.frame(services)
            look("frame 1")
            let held = tabs.resolve(answered, machine: machine) == answered // the daemon's own answer, which aliases the made-up id, has not come
            print("NEWTAB-FRAME \(row) frame 1 ran \(held ? "with the made-up answer only (the state of the runs on a Mac)" : "after the daemon's own answer: the made-up state was not held")")
            if held {
                let page = pane.view.displayedAgentPaneView
                #expect(pane.currentTabKey == made && page != nil && page === tabs.views[injected],
                        "at frame 1 the pane does not show the page that the store made under the answered id: shown \(pane.currentTabKey ?? "none"), page \(page != nil), the store's page under that id \(tabs.views[injected] != nil)")
            }
            let underDaemonsID = { pane.view.displayedAgentPaneView.map { $0.model.newTab != nil && pane.view.content === $0 } == true && pane.currentTabKey != made && pane.currentTabKey != answered }
            for count in 2...Self.answeredFrames where !underDaemonsID() {
                await Self.frame(services)
                look("frame \(count)")
            }
            #expect(underDaemonsID(), "the pane did not show the new tab's page under the daemon's own id within \(Self.answeredFrames) frames: \(last)")
            #expect(faults.isEmpty, "the pane showed an empty body, the tab before, or no New Tab page or picture: \(faults.prefix(3))")
        }
    }

    /// A cold New Tab key whose page view cannot be made at its frame: the window's first frame has not committed, and no
    /// page view is made before it (`LaunchPageDeferral`, the app's own launch gate, bound as at launch). The pane keeps
    /// the New Tab picture there, never an empty body. The tab before, which the pane let go at that frame, has its alpha
    /// back (another pane that shows it draws it; one whose page never comes is not left clear) and draws nothing in this
    /// pane. The page comes once the gate opens, and the picture goes with its show. The row's app has its own launch
    /// readiness (with that gate), so no other test in the process waits on the closed gate.
    @Test func aColdNewTabWhosePageWaitsKeepsItsPictureAndGivesTheTabBeforeItsAlphaBack() async throws {
        let row = "cn-page-at-frame-picture-waits"
        try await Self.withAnEmptyPool(row, launchReveal: LaunchReveal()) { services, _, pane, _ in
            defer { Self.dropPictures(services) }
            let (old, _) = try await Self.storedPictureOverATerminal(row, services, pane)
            let area = Self.pageArea(pane, size: pane.view.contentHost.bounds.size), had = Set(pane.stripModel.tabs.map(\.id.rawValue))
            services.launchReveal.markAllReady() // the launch is over, as for the process's own readiness after a first row
            let firstFrame = FirstFrameGate()
            services.launchReveal.pages.bind(firstFrame) { _ in }
            defer { firstFrame.open() } // the gate holds nothing after the row
            NewTabPage.open(in: pane, seed: nil)
            let made = try #require(pane.stripModel.selectedID?.rawValue, "the open selected no tab")
            try #require(services.agentTabs.isNewTabPage(made) && !had.contains(made), "the open did not select a new New Tab page")
            await Self.frame(services)
            pane.view.layoutSubtreeIfNeeded()
            let host = pane.view.contentHost
            let waiting = Self.pictureFrameState(pane, old: old, page: nil, had: had, area: area)
            print("NEWTAB-FRAME \(row) frame 1, the page waits: \(waiting.words); the tab before alpha \(old.alphaValue), in the host \(old.superview === host)")
            // The same tab under either of its ids: the daemon's tab can be listed before this frame, and the selection then
            // moves to the daemon's id (the store's alias, else its record of the tab that replaced the stand-in).
            let replaced = pane.daemon.store.creations.replacement(ofStandIn: made, in: pane.pane)?.id
            let ids = [made, services.agentTabs.resolve(made, machine: pane.daemon.machineID)] + (replaced.map { [$0] } ?? [])
            try #require(pane.currentTabKey.map(ids.contains) == true && pane.view.content == nil, "setup: the page did not wait for the gate (the new tab's ids \(ids)): \(waiting.words)")
            #expect(host.keyCover != nil && waiting.newTabInFront, "at frame 1 the pane does not keep the New Tab picture in front: \(waiting.words)")
            #expect(old.alphaValue == 1, "at frame 1 the tab before, let go by the pane, keeps an alpha of \(old.alphaValue): \(waiting.words)")
            #expect(old.superview !== host || old.isHiddenOrHasHiddenAncestor, "at frame 1 the tab before draws in the pane under the picture: \(Self.drawState(old))")
            firstFrame.open() // the first frame committed: the waiting page is made and shown now
            await Self.frame(services)
            pane.view.layoutSubtreeIfNeeded()
            let page = pane.view.displayedAgentPaneView.flatMap { $0.model.newTab != nil ? $0 : nil }
            let shown = Self.pictureFrameState(pane, old: old, page: page, had: had, area: area)
            print("NEWTAB-FRAME \(row) the frame after the gate opened: \(shown.words)")
            #expect(page != nil && host.keyCover == nil && shown.newTabInFront, "after the gate opened the pane does not show the New Tab page with the picture gone: \(shown.words)")
            #expect(old.alphaValue == 1, "after the page showed the tab before keeps an alpha of \(old.alphaValue)")
        }
    }

    /// The frames the answered row waits for the daemon's own answer and listing: 30 frames are 250 ms at 120 Hz and
    /// 500 ms at 60 Hz; runs on a Mac showed the page under the daemon's id at frame 2.
    static let answeredFrames = 30

    /// Takes the row's made-up answer out of the store, and nothing of the real tab: the daemon's own answer, if it came,
    /// went through the made-up id and points it at the real tab, so a release by that id would release the real tab's
    /// page. The made-up id stops pointing anywhere first; then only a page made under it goes, and the stand-in's alias.
    static func forgetAnswer(_ made: String, _ answered: String, machine: String, in tabs: AgentTabStore) {
        let injected = AgentTabKey(machine: machine, key: answered), standIn = AgentTabKey(machine: machine, key: made)
        _ = tabs.aliases.removeValue(forKey: injected)
        if tabs.views[injected] != nil { tabs.release(answered, machine: machine) }
        if tabs.aliases[standIn] == answered { _ = tabs.aliases.removeValue(forKey: standIn) }
    }

    /// The setup of these rows: a terminal tab shown with no hold, the key's page cold, and a picture with clear areas
    /// stored at the pane's host size and look. Returns the terminal's view and its tab's key.
    static func storedPictureOverATerminal(_ row: String, _ services: AppServices, _ pane: PaneController) async throws -> (NSView, String) {
        let terminal = try await NewTabHoldMovesItsPageTests.terminalTab(in: pane, services)
        NewTabOpenFramesTests.useEachNewTabPage(services)
        let old = try #require(pane.view.content, "setup: the pane shows no tab before the key")
        try #require(pane.view.hostsContent && pane.view.paintHold.kept == nil && draws(old), "setup: the tab before does not draw with no hold: \(drawState(old))")
        let size = pane.view.contentHost.bounds.size, appearance = pane.view.launchImageAppearance, frames = AgentPaneNewTabFrame.shared
        try #require(size.width > 0 && size.height > 0, "setup: the pane's content host has no size: \(size)")
        let picture = clearAreaPicture(size)
        frames.store(picture, size: size, appearance: appearance, generation: frames.generation)
        try #require(frames.image(size: size, appearance: appearance) === picture, "setup: the store gives no picture for this pane's size and look")
        print("NEWTAB-FRAME \(row) setup: the tab before \(type(of: old)), host \(pane.view.contentHost.frame), picture \(size)")
        return (old, terminal)
    }

    /// Whether the pane's shown content draws and is in front: in the host, drawing (``draws(_:)``), no hold keeps
    /// another view, and no drawn view of the host lies above it. With the facts in words.
    static func endState(_ pane: PaneController, old: NSView) -> (shownDrawsInFront: Bool, words: String) {
        let view = pane.view, host = view.contentHost, kept = view.paintHold.kept
        let drawn = host.subviews.filter { !$0.isHidden && $0.alphaValue > 0 }
        let name = { (shown: NSView?) in shown.map { String(describing: type(of: $0)) } ?? "nil" }
        guard let shown = view.content else { return (false, "the pane shows no content; hold keeps \(name(kept))") }
        let above = drawn.firstIndex(of: shown).map { Array(drawn[($0 + 1)...]) } ?? []
        let inFront = view.hostsContent && shown.superview === host && draws(shown) && kept == nil && above.isEmpty
        var words = "selected \(pane.stripModel.selectedID?.rawValue ?? "none"), shown \(pane.currentTabKey ?? "none"); "
        words += "content \(name(shown)), the tab before \(shown === old), \(drawState(shown)); hold keeps \(name(kept)); "
        words += "drawn above it \(above.map { "\(name($0)) at \($0.frame), picture \($0.layer?.contents != nil)" }); "
        words += "the tab before: \(drawState(old)); launch picture \(view.launchImageView.map { "set, hidden \($0.isHidden)" } ?? "not set")"
        return (inFront, words)
    }
}
