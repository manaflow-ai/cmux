import AppKit
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
import Testing

/// A cold New Tab key over a tab with content, while the app holds a picture of the New Tab page for this pane's size
/// and look. The person reported a New Tab that is not atomic: the strip showed the new tab's cell, and the pane's body
/// still showed the tab before (or an empty body) for a moment before the New Tab page showed.
///
/// The rule: in the frame in which the strip first shows the new tab's cell, and in each frame after it, the pane's
/// body shows the New Tab page (its live page once it painted, else its picture), never the tab before. The page view
/// itself is still made at the next frame (the frame rule above).
///
/// What a person sees is read from the view tree: the view that the pane's paint hold keeps (the hold keeps the
/// incoming page clear above it), else the top subview of the content host that draws (not hidden, alpha above 0).
/// A New Tab page that has not painted is clear over its picture: it counts as the page only with its picture under it.
///
/// The picture is put in the app's store of New Tab pictures through the store's own call (the call that a painted
/// page's capture makes): pages in the test host never paint, so no page here would store one.
extension NewTabPageAtItsFrameTests {
    @Test func aColdNewTabShowsItsPictureWithItsCellAndNeverTheTabBefore() async throws {
        let row = "cn-page-at-frame-picture-cold"
        try await Self.withAnEmptyPool(row) { services, _, pane, _ in
            let tabs = services.agentTabs
            _ = try await NewTabHoldMovesItsPageTests.terminalTab(in: pane, services)
            NewTabOpenFramesTests.useEachNewTabPage(services) // no tab takes an idle page: the key's page is cold
            let old = try #require(pane.view.content, "setup: the pane shows no tab before the key")
            try #require(pane.view.hostsContent && pane.view.paintHold.kept == nil, "setup: the pane does not show its tab with no hold before the key")
            let host = pane.view.contentHost, size = host.bounds.size, appearance = pane.view.launchImageAppearance
            try #require(size.width > 0 && size.height > 0, "setup: the pane's content host has no size: \(size)")
            let frames = AgentPaneNewTabFrame.shared
            let picture = NSImage(size: size, flipped: false) { rect in
                NSColor.systemTeal.setFill()
                rect.fill()
                return true
            }
            frames.store(picture, size: size, appearance: appearance, generation: frames.generation)
            try #require(frames.image(size: size, appearance: appearance) === picture, "setup: the store gives no picture for this pane's size and look")
            let had = Set(pane.stripModel.tabs.map(\.id.rawValue))
            print("NEWTAB-FRAME \(row) setup: the tab before \(type(of: old)), host \(host.bounds), look \(appearance?.rawValue ?? "none"), tabs before \(had.count)")

            NewTabPage.open(in: pane, seed: nil)
            let made = try #require(pane.stripModel.selectedID?.rawValue, "the open selected no tab")
            try #require(tabs.isNewTabPage(made) && !had.contains(made), "the open did not select a new New Tab page")
            for moment in ["the key's turn", "frame 1", "frame 2", "frame 3"] {
                if moment != "the key's turn" { await Self.frame(services) }
                let page = tabs.existingView(made) ?? pane.currentTabKey.flatMap { tabs.existingView($0) }
                let state = Self.pictureFrameState(pane, old: old, page: page, had: had)
                print("NEWTAB-FRAME \(row) \(moment): \(state.words); the store still holds the picture \(frames.image(size: size, appearance: appearance) === picture)")
                #expect(state.newCell, "at \(moment) the strip does not show the new tab's cell: \(state.words)")
                #expect(!state.oldInFront, "at \(moment) the pane's body shows the tab before the new one: \(state.words)")
                #expect(state.newTabInFront, "at \(moment) the pane's body shows neither the New Tab page nor its picture: \(state.words)")
            }
        }
    }

    /// One moment of the picture row: whether the strip shows a new cell, whether the tab before is in front (kept by
    /// the hold or on top), whether the New Tab page or its picture is in front, and the facts in words.
    static func pictureFrameState(_ pane: PaneController, old: NSView, page: AgentPaneView?, had: Set<String>)
        -> (newCell: Bool, oldInFront: Bool, newTabInFront: Bool, words: String) {
        let view = pane.view, host = view.contentHost, kept = view.paintHold.kept
        let drawn = host.subviews.filter { !$0.isHidden && $0.alphaValue > 0 }
        let front = kept ?? drawn.last
        let launch = view.launchImageView.flatMap { $0.superview === host && !$0.isHidden ? $0 : nil }
        // A picture: a view with no subviews whose layer holds an image over the whole host, not the tab before or the page.
        let isPicture = { (shown: NSView) in
            shown !== old && shown !== page && shown.subviews.isEmpty && shown.layer?.contents != nil && shown.frame.size == host.bounds.size
        }
        let pageShows = front != nil && front === page && (page?.model.hasPainted == true || launch != nil)
        let newTabInFront = kept == nil && (pageShows || front.map(isPicture) == true)
        let cells = view.stripView.presentedTabIDs.map(\.rawValue).filter { !had.contains($0) }
        let name = { (shown: NSView?) in shown.map { String(describing: type(of: $0)) } ?? "nil" }
        let top = drawn.suffix(4).map { "\(name($0))\($0 === old ? " (the tab before)" : $0 === page ? " (the page)" : isPicture($0) ? " (a picture)" : "")" }
        var words = "strip new cells \(cells), selected \(pane.stripModel.selectedID?.rawValue ?? "none"), shown \(pane.currentTabKey ?? "none"); "
        words += "content \(name(view.content)), hosts content \(view.hostsContent); "
        words += "hold keeps \(kept.map { "\(name($0)), the tab before \($0 === old)" } ?? "nothing"); "
        words += "front \(name(front)), the tab before \(front === old), the page \(front != nil && front === page), a picture \(front.map(isPicture) == true); "
        words += "launch picture \(launch.map { "set, frame \($0.frame)" } ?? "not set"); top views \(top); "
        words += "page \(page.map { "made, painted \($0.model.hasPainted), alpha \($0.alphaValue), in the host \($0.superview === host)" } ?? "none"); host \(host.bounds)"
        return (!cells.isEmpty, front === old, newTabInFront, words)
    }
}
