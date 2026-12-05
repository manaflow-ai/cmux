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
/// What a person sees is read from the view tree, after the pane's layout (the window lays out before it draws, so the
/// read is what the next drawing shows). The state read, and why it decides the pixels:
///
/// - The content host clips its subviews and draws them in their order. So the view in front is the one that the
///   pane's paint hold keeps (the hold keeps the incoming page clear above it), else the last subview of the host that
///   draws (not hidden, alpha above 0).
/// - A picture of the New Tab page keeps its page's clear areas (`AgentPaneNewTabFrame.capture`). Under a picture in
///   front, each view behind it shows through those areas. So the tab before must draw nothing at all: AppKit draws a
///   view's layer only when the view is in a window, it and each of its superviews are not hidden, and each of them
///   has an alpha above 0 (a view's alpha is its layer's opacity). A view that fails one of these gives no pixel. (A
///   Chromium page draws in a child window, which follows the same alpha and hidden state,
///   `PageWebView.syncChromiumVisibility`; the package's tests have WebKit pages, which draw in their own layer.)
/// - A picture counts only at the place where the New Tab page will show: its rect in the pane is the page's area,
///   and its size is the picture's (a picture drawn top-left in a larger view shows the page moved by the strip).
///
/// The picture is put in the app's store of New Tab pictures through the store's own call (the call that a painted
/// page's capture makes): pages in the test host never paint, so no page here would store one. Each row takes its
/// pictures out of the store when it ends (``dropPictures(_:)``): the store is the process's.
extension NewTabPageAtItsFrameTests {
    /// The tab before is a terminal, under the strip; the picture has clear areas.
    @Test func aColdNewTabShowsItsPictureWithItsCellAndNeverTheTabBefore() async throws {
        let row = "cn-page-at-frame-picture-cold"
        try await Self.withAnEmptyPool(row) { services, _, pane, _ in
            defer { Self.dropPictures(services) }
            _ = try await NewTabHoldMovesItsPageTests.terminalTab(in: pane, services)
            try await Self.coldKeyOverItsPicture(row, services, pane, size: pane.view.contentHost.bounds.size)
        }
    }

    /// The tab before is a chat whose tools share the tab row: the content host is the whole pane, and the New Tab page
    /// will show under the strip. The picture is at the size that the product's capture stores for this pane (the
    /// page's own host, under the strip), not at the host's size at the key.
    @Test func aColdNewTabOverAChatInTheTabRowShowsItsPictureUnderTheStrip() async throws {
        let row = "cn-page-at-frame-picture-row"
        try await Self.withAnEmptyPool(row) { services, _, pane, _ in
            defer { Self.dropPictures(services) }
            _ = try await NewTabHoldMovesItsPageTests.terminalTab(in: pane, services)
            try #require(pane.openAgentTab(placed: false), "setup: the pane opened no chat")
            // The chat shows with no hold (a chat in the test host never paints: the hold keeps the terminal up to its limit).
            try await PasswordManagerRouteTests.until({
                pane.view.displayedAgentPaneView.map { $0.model.newTab == nil } == true && pane.view.paintHold.kept == nil
                    && pane.view.contentHost.frame.size == pane.view.bounds.size
            }, within: .seconds(10), report: {
                "setup: the pane shows \(pane.view.content.map { String(describing: type(of: $0)) } ?? "nothing"), hold keeps \(pane.view.paintHold.kept != nil), "
                    + "host \(pane.view.contentHost.frame) in a pane of \(pane.view.bounds): no chat in the tab row"
            })
            let size = NewTabSparePool.newTabContentSize(in: pane)
            try #require(size != pane.view.contentHost.bounds.size, "setup: the New Tab page's size is the host's: \(size)")
            try await Self.coldKeyOverItsPicture(row, services, pane, size: size, groundUnderPicture: true)
        }
    }

    /// Stores a picture with clear areas at `size`, presses Cmd-T once, and checks the key's turn and 3 frames.
    /// `groundUnderPicture`: the host paints no ground at the key (a chat in the tab row painted it), so the picture's own
    /// view must paint the host's resting ground under its clear areas, else the window's backdrop shows there.
    static func coldKeyOverItsPicture(_ row: String, _ services: AppServices, _ pane: PaneController, size: CGSize, groundUnderPicture: Bool = false) async throws {
        let tabs = services.agentTabs
        NewTabOpenFramesTests.useEachNewTabPage(services)
        let old = try #require(pane.view.content, "setup: the pane shows no tab before the key")
        try #require(pane.view.hostsContent && pane.view.paintHold.kept == nil, "setup: the pane does not show its tab with no hold before the key")
        try #require(draws(old), "setup: the tab before does not draw: \(drawState(old))")
        let appearance = pane.view.launchImageAppearance, area = pageArea(pane, size: size)
        try #require(size.width > 0 && size.height > 0, "setup: the New Tab page has no size: \(size)")
        let picture = clearAreaPicture(size)
        let frames = AgentPaneNewTabFrame.shared
        frames.store(picture, size: size, appearance: appearance, generation: frames.generation)
        try #require(frames.image(size: size, appearance: appearance) === picture, "setup: the store gives no picture for this pane's size and look")
        let had = Set(pane.stripModel.tabs.map(\.id.rawValue))
        print("NEWTAB-FRAME \(row) setup: the tab before \(type(of: old)), host \(pane.view.contentHost.frame), picture \(size) at \(area), look \(appearance?.rawValue ?? "none"), tabs before \(had.count)")

        NewTabPage.open(in: pane, seed: nil)
        let made = try #require(pane.stripModel.selectedID?.rawValue, "the open selected no tab")
        try #require(tabs.isNewTabPage(made) && !had.contains(made), "the open did not select a new New Tab page")
        for moment in ["the key's turn", "frame 1", "frame 2", "frame 3"] {
            if moment != "the key's turn" { await frame(services) }
            pane.view.layoutSubtreeIfNeeded()
            let page = tabs.existingView(made) ?? pane.view.displayedAgentPaneView.flatMap { $0.model.newTab != nil ? $0 : nil }
            let state = pictureFrameState(pane, old: old, page: page, had: had, area: area)
            print("NEWTAB-FRAME \(row) \(moment): \(state.words); the store still holds the picture \(frames.image(size: size, appearance: appearance) === picture)")
            #expect(state.newCell, "at \(moment) the strip does not show the new tab's cell: \(state.words)")
            #expect(!state.oldInFront, "at \(moment) the pane's body shows the tab before the new one: \(state.words)")
            #expect(state.newTabInFront, "at \(moment) the pane's body shows neither the New Tab page nor its picture at the page's place: \(state.words)")
            #expect(!draws(old), "at \(moment) the tab before draws under the New Tab picture's clear areas: \(state.words)")
            if groundUnderPicture, moment == "the key's turn" {
                let host = pane.view.contentHost, cover = host.keyCover, hostGround = host.layer?.backgroundColor
                let ground = "host ground \(hostGround.map { "\($0)" } ?? "none"), resting ground \(host.restingGround.map { "\($0)" } ?? "none (see-through)"), picture ground \(cover?.layer?.backgroundColor.map { "\($0)" } ?? "none")"
                // An opaque look: the picture's view paints the resting ground. A see-through one (no resting ground): it
                // paints none, as the resting page shows the window's backdrop. The line says which ran.
                print("NEWTAB-FRAME \(row) \(moment) ground (\(host.restingGround == nil ? "see-through look: no ground expected" : "opaque look: the resting ground expected")): \(ground)")
                #expect(cover != nil && (hostGround?.alpha ?? 0) == 0, "at \(moment) no picture, or the host paints a ground of its own: \(ground)")
                if let resting = host.restingGround {
                    #expect(cover?.layer?.backgroundColor == resting, "at \(moment) the picture's clear areas do not show the pane's resting ground: \(ground)")
                } else {
                    #expect((cover?.layer?.backgroundColor?.alpha ?? 0) == 0, "at \(moment) the picture paints a ground in a see-through look: \(ground)")
                }
            }
        }
    }

    /// A picture whose lower half is clear, as a captured page's clear areas are.
    static func clearAreaPicture(_ size: CGSize) -> NSImage {
        NSImage(size: size, flipped: false) { rect in
            NSColor.systemTeal.setFill()
            NSRect(x: rect.minX, y: rect.midY, width: rect.width, height: rect.height / 2).fill()
            return true
        }
    }

    /// Where the New Tab page shows in `pane`, in the pane's coordinates: the pane's width (the host's, beside a
    /// vertical tab list) and `size`'s height, on the side away from the strip.
    static func pageArea(_ pane: PaneController, size: CGSize) -> NSRect {
        let view = pane.view, host = view.convert(view.contentHost.bounds, from: view.contentHost)
        let strip = view.bounds.height - size.height, nearTop = (view.barPosition == .top) == view.isFlipped
        return NSRect(x: host.minX, y: view.bounds.minY + (nearTop ? strip : 0), width: size.width, height: size.height)
    }

    /// Whether `view` gives any pixel: in a window, not hidden, and no alpha of 0 on it or a superview.
    static func draws(_ view: NSView) -> Bool {
        view.window != nil && !view.isHiddenOrHasHiddenAncestor && !sequence(first: view, next: \.superview).contains { $0.alphaValue == 0 }
    }

    /// `view`'s drawing state in words: hidden, alpha, in the tree, frame.
    static func drawState(_ view: NSView) -> String {
        let clear = sequence(first: view, next: \.superview).first { $0.alphaValue == 0 }
        return "hidden \(view.isHiddenOrHasHiddenAncestor), alpha \(view.alphaValue), cleared by \(clear.map { String(describing: type(of: $0)) } ?? "none"), "
            + "in a window \(view.window != nil), superview \(view.superview.map { String(describing: type(of: $0)) } ?? "none"), frame \(view.frame)"
    }

    /// Takes every New Tab picture out of the app's store (a change of the picked model drops them all), so no later
    /// test in this process draws this row's picture.
    static func dropPictures(_ services: AppServices) {
        AgentPaneNewTabFrame.shared.modelChanged(AgentPaneRememberedPick(agent: "test-drop-\(UUID().uuidString)"), by: AgentPaneModel(host: services.agentTabs.host))
    }

    /// One moment of a picture row: whether the strip shows a new cell, whether the tab before is in front (kept by
    /// the hold or on top), whether the New Tab page or its picture is in front at `area` (the pane's coordinates),
    /// and the facts in words.
    static func pictureFrameState(_ pane: PaneController, old: NSView, page: AgentPaneView?, had: Set<String>, area: NSRect)
        -> (newCell: Bool, oldInFront: Bool, newTabInFront: Bool, words: String) {
        let view = pane.view, host = view.contentHost, kept = view.paintHold.kept
        let drawn = host.subviews.filter { !$0.isHidden && $0.alphaValue > 0 }
        let front = kept ?? drawn.last
        let launch = view.launchImageView.flatMap { $0.superview === host && !$0.isHidden ? $0 : nil }
        let rect = { (shown: NSView) in view.convert(shown.bounds, from: shown) }
        let atArea = { (shown: NSView) in
            let shownAt = rect(shown)
            return abs(shownAt.minX - area.minX) <= 0.5 && abs(shownAt.minY - area.minY) <= 0.5 && abs(shownAt.width - area.width) <= 0.5 && abs(shownAt.height - area.height) <= 0.5
        }
        // A picture: a view with no subviews whose layer holds an image, at the page's area, not the tab before or the page.
        let isPicture = { (shown: NSView) in shown !== old && shown !== page && shown.subviews.isEmpty && shown.layer?.contents != nil && atArea(shown) }
        let pageShows = front != nil && front === page && (page?.model.hasPainted == true || launch.map(atArea) == true)
        let newTabInFront = kept == nil && (pageShows || front.map(isPicture) == true)
        let cells = view.stripView.presentedTabIDs.map(\.rawValue).filter { !had.contains($0) }
        let name = { (shown: NSView?) in shown.map { String(describing: type(of: $0)) } ?? "nil" }
        let top = drawn.suffix(4).map { "\(name($0))\($0 === old ? " (the tab before)" : $0 === page ? " (the page)" : isPicture($0) ? " (a picture)" : "") at \(rect($0))" }
        var words = "strip new cells \(cells), selected \(pane.stripModel.selectedID?.rawValue ?? "none"), shown \(pane.currentTabKey ?? "none"); "
        words += "content \(name(view.content)), hosts content \(view.hostsContent); "
        words += "hold keeps \(kept.map { "\(name($0)), the tab before \($0 === old)" } ?? "nothing"); "
        words += "front \(name(front)), the tab before \(front === old), the page \(front != nil && front === page), a picture \(front.map(isPicture) == true); "
        words += "the tab before draws \(draws(old)): \(drawState(old)); "
        words += "launch picture \(launch.map { "set at \(rect($0))" } ?? "not set"); top views \(top); "
        words += "page \(page.map { "made, painted \($0.model.hasPainted), alpha \($0.alphaValue), in the host \($0.superview === host)" } ?? "none"); "
        words += "host \(host.frame), page area \(area)"
        return (!cells.isEmpty, front === old, newTabInFront, words)
    }
}
