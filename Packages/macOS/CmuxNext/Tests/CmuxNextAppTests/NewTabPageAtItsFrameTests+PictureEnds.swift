import AppKit
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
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
    /// turn, so no frame comes before it; the daemon's own answer and listing come later and end the row.
    ///
    /// At the key's turn and at each frame until the pane shows the page under the daemon's id: the New Tab page or its
    /// picture is in front at the page's place, the tab before draws nothing, and the pane's body is never empty.
    @Test func aColdNewTabAnsweredBeforeItsTabIsListedNeverShowsAnEmptyBody() async throws {
        let row = "cn-page-at-frame-picture-answered"
        try await Self.withAnEmptyPool(row) { services, _, pane, _ in
            defer { Self.dropPictures(services) }
            let (old, _) = try await Self.storedPictureOverATerminal(row, services, pane)
            let area = Self.pageArea(pane, size: pane.view.contentHost.bounds.size), had = Set(pane.stripModel.tabs.map(\.id.rawValue))
            NewTabPage.open(in: pane, seed: nil)
            let made = try #require(pane.stripModel.selectedID?.rawValue, "the open selected no tab")
            try #require(services.agentTabs.isNewTabPage(made) && !had.contains(made), "the open did not select a new New Tab page")
            let machine = pane.daemon.machineID, answered = "tab_newtab_answered_\(UUID().uuidString.prefix(8))"
            services.agentTabs.rekey(made, to: answered, machine: machine)
            defer { services.agentTabs.release(answered, machine: machine) } // the page made under that id, if any: no tab lists it
            try #require(services.agentTabs.isNewTabPage(made), "setup: the answer took the New Tab page away from the tab")
            var pageShown = false
            for moment in ["the key's turn"] + (1...12).map({ "frame \($0)" }) {
                if moment != "the key's turn" { await Self.frame(services) }
                pane.view.layoutSubtreeIfNeeded()
                let page = pane.view.displayedAgentPaneView.flatMap { $0.model.newTab != nil ? $0 : nil }
                let state = Self.pictureFrameState(pane, old: old, page: page, had: had, area: area)
                let body = pane.view.contentHost.subviews.filter { !$0.isHidden && $0.alphaValue > 0 }
                print("NEWTAB-FRAME \(row) \(moment): \(state.words); the store lists the shown tab \(pane.pane.tabs.contains { $0.id == pane.currentTabKey })")
                #expect(!body.isEmpty, "at \(moment) the pane's body is empty: \(state.words)")
                #expect(!state.oldInFront && state.newTabInFront, "at \(moment) the pane's body shows neither the New Tab page nor its picture at the page's place: \(state.words)")
                #expect(!Self.draws(old), "at \(moment) the tab before draws: \(state.words)")
                pageShown = pageShown || (page != nil && pane.view.content === page && pane.currentTabKey != made)
                if pageShown { break }
            }
            #expect(pageShown, "the pane never showed the new tab's page under the daemon's id")
        }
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
