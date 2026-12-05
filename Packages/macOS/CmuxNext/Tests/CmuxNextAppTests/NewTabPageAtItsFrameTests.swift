import AppKit
import CmuxNextActions
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextControl
import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextDesignTokens
@testable import CmuxNextTabs
import CmuxNextTestSupport
import CmuxNextWakeupsTestSupport
import CmuxTheme
import Foundation
import Testing

/// A New Tab key with no prewarmed page to adopt made its page view (a web view) in the key's own turn of the main
/// thread: the create path showed the new tab directly, round the frame rule that every other selection obeys
/// (`ContentPresentationScheduler`: only the selection a pane has at frame time is shown, one new surface a frame
/// at most). A held Cmd-T so made one page for each key, also for a tab that no frame showed.
///
/// The frame rule for a new tab's page (decision 2026-11-16): the tab is in the pane's model at its key; its page view
/// is made at the next frame, for the tab that the pane has selected then, and the strip's cell for it shows in that
/// same frame (New Tab is atomic: the cell came at the key and the page a frame later). These hold it with an empty
/// pool, so each page here is a cold one:
///
/// - the new tab's cell and its page show at one frame, not the cell at the key;
/// - a run of keys in one turn makes no page view before a frame and one at the next frame;
/// - a tab closed before its frame gets no page view;
/// - a key typed before that frame still waits for the new tab's field;
/// - a tab closed before that frame takes its typed keys with it.
///
/// Frames are the app's own. A test waits for one by an event: a probe that stands in the scheduler's queue behind
/// the pane. No wait of these tests polls and none reads a clock. (The shared setup that starts the app and finds
/// its focused pane is the base's, and waits in its own way before a test's first line.)
///
/// The engine: each page view here is a real one, and each test prints the engine of each page view that it made
/// (`engine-of-test:` in the run's output). The package's tests have no Chromium host, so that engine is WebKit: a
/// pass here holds the rule of the host code, and is no proof of the look or the times of a Chromium page.
@MainActor @Suite(.serialized, .timeLimit(.minutes(3)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"),
                  .closesItsWindows)
struct NewTabPageAtItsFrameTests {
    /// Stands in the presentation scheduler's queue: its show is the event that a frame's drain ran. Its content is
    /// alive, so it spends nothing of the frame's budget, and it has no focus, so the focused pane shows before it.
    @MainActor private final class FrameProbe: PresentablePane {
        var onShow: () -> Void = {}
        var selectedContentIsAlive: Bool { true }
        var isFocusedInWorkspace: Bool { false }
        func showSelected() { onShow() }
        func showWhileWaiting() {}
    }

    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    /// Drops every New Tab picture the app holds (a content change does: ``AgentPaneNewTabFrame``), so a cold New Tab page
    /// has none to show at once and takes the pane's paint hold: the rows below judge that hold, which a picture skips.
    static func dropNewTabPictures() {
        AgentPaneNewTabFrame.shared.modelChanged(AgentPaneRememberedPick(agent: "test-\(UUID().uuidString)"), by: AgentPaneModel(host: NoHost(), newTab: AgentPaneNewTab(kind: .agent)))
    }

    /// At a paint hold's end: the strip's selected cell names the tab the pane shows, and that tab's view shows.
    static func stripAgrees(_ pane: PaneController) -> (agrees: Bool, cell: [String], shown: String?) {
        let cell = pane.view.stripView.cells.filter { $0.value.isSelected }.map(\.key.rawValue)
        return (cell == [pane.currentTabKey].compactMap { $0 } && pane.view.content?.isOpaqueUpToItsWindow == true, cell, pane.currentTabKey)
    }

    /// Cmd-T in `pane`, as the key reaches the app: the person's `newTab.default` action on the pane (the key's own route,
    /// `PaneVerbsKeyTurnTests`), with the app's own tab store, picture store, key route and theme. Returns the tab it
    /// selected, a New Tab page.
    @discardableResult
    static func cmdT(_ services: AppServices, _ pane: PaneController) throws -> TabID {
        let before = pane.stripModel.selectedID
        let ran = services.registry.perform("newTab.default", invocation: ActionInvocation(target: ActionTargetRef(kind: .pane, id: pane.paneKey), origin: .user))
        try #require(ran, "Cmd-T did not run in the pane")
        let made = try #require(pane.stripModel.selectedID, "Cmd-T selected no tab")
        try #require(made != before && services.agentTabs.isNewTabPage(made.rawValue), "Cmd-T did not select a new New Tab page in the pane")
        return made
    }

    /// A clear picture of a New Tab page's own area in a pane of `size` with `look` (its pane less the row, at its scale).
    static func newTabPicture(_ size: CGSize, _ look: AgentPaneNewTabFrame.Look) throws -> NSImage {
        let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * look.scale), pixelsHigh: Int((size.height - look.row) * look.scale),
                                                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        rep.size = NSSize(width: size.width, height: size.height - look.row)
        let picture = NSImage(size: rep.size)
        picture.addRepresentation(rep)
        return picture
    }

    /// What a cold page's picture lookup sees now, for a failure message: the shown page's row and whether it stands in at
    /// once, the look of a lookup for it in the pane, the look the picture was stored with, and the pane's shown and
    /// selected tabs.
    static func pictureState(_ pane: PaneController, stored: AgentPaneNewTabFrame.Look) -> String {
        let host = pane.view.contentHost, size = host.bounds.size, page = pane.view.content as? AgentPaneView
        let lookup = page.flatMap { AgentPaneNewTabFrame.shared.look(in: host, size: size, row: $0.newTabRow(in: size)) }
        return "page row \(page.map { $0.newTabRow(in: size) } ?? -1), stands in \(page?.standsInAtOnce ?? false), lookup \(String(describing: lookup)), "
            + "stored \(stored), window scale \(host.window?.backingScaleFactor ?? 0), shown \(pane.currentTabKey ?? "none"), selected \(pane.stripModel.selectedID?.rawValue ?? "none")"
    }

    /// Closes the setup's New Tab page `setup` and returns after a frame, so the row's Cmd-T opens from the tab before it
    /// with no hold left: a page that never paints (this host) keeps its own hold live, and a reused page keeps it too.
    static func closeSetupPage(_ setup: TabID, _ services: AppServices, _ pane: PaneController) async throws {
        pane.close([setup])
        await Self.frame(services)
        try #require(pane.view.paintHold.kept == nil, "setup: a hold keeps a view after the setup page closed")
        try #require(pane.currentTabKey != setup.rawValue, "setup: the pane still shows the closed setup page")
    }

    /// The two-limit row's state at one moment: the tab the pane shows, the tab its strip selects, whether the hold
    /// still owns the selection, and whether it still keeps `kept` (the view kept before the second key).
    static func selectionState(_ pane: PaneController, kept: NSView) -> String {
        let hold = pane.view.paintHold
        return "shown \(pane.currentTabKey ?? "none"), selected \(pane.stripModel.selectedID?.rawValue ?? "none"), "
            + "owns selection \(hold.ownsSelection), keeps the same view \(hold.kept === kept)"
    }

    /// Which hold keeps a view at the second Cmd-T of a picture row (rows that took a hold although a picture of an
    /// equal look was held): the setup page's own hold, still live because that page never paints here (the view kept
    /// before the key is kept after it), or a new hold begun at the key (it keeps the setup page).
    static func keptState(_ pane: PaneController, before: NSView?, setupPage: NSView) -> String {
        let now = pane.view.paintHold.kept
        let name = { (view: NSView?) in view.map { "\(type(of: $0))@\(UInt(bitPattern: ObjectIdentifier($0).hashValue))" } ?? "none" }
        return "kept before the key \(name(before)), kept now \(name(now)), the same view \(before != nil && before === now), "
            + "now the setup page \(now === setupPage)"
    }

    /// The content host's sizes around a picture row's Cmd-T, for a failure message: just before the key (what the picture
    /// lookup at the show's decision reads), the pane size the picture was stored for, after the frame, and the strip; and
    /// whether the kept view is a New Tab page (the pane's tab before the key) and has painted.
    static func sizeState(_ pane: PaneController, atKey: CGSize, stored: CGSize) -> String {
        let kept = pane.view.paintHold.kept as? AgentPaneView
        return "host size before the key \(atKey), stored picture size \(stored), host size after the frame \(pane.view.contentHost.bounds.size), "
            + "strip height \(pane.view.stripHeight), kept is a New Tab page \(kept.map { $0.model.newTab != nil } ?? false), kept painted \(kept?.model.hasPainted ?? false)"
    }

    /// The omnibar rows a cold page's picture lookup can read, for a picture row's log after its frame: the main screen's
    /// backing scale (or none), the pane window's, the shown page's row on the main screen's pixels (what a page out of a
    /// window measured before the lookup passed the host's scale: its fallback scale, 2 with no main screen), on the
    /// window's pixels (the lookup's row now), its row in the window after install, and the stored look's row.
    static func rowLine(_ pane: PaneController, stored: AgentPaneNewTabFrame.Look) -> String {
        let host = pane.view.contentHost, size = host.bounds.size, page = pane.view.content as? AgentPaneView
        let main = NSScreen.main?.backingScaleFactor, window = host.window?.backingScaleFactor
        return "main screen scale \(main.map { "\($0)" } ?? "no main screen"), window scale \(window.map { "\($0)" } ?? "no window"), "
            + "row on the main screen's pixels \(page.map { $0.newTabRow(in: size, scale: main ?? 2) } ?? -1), "
            + "row on the window's pixels \(page.map { $0.newTabRow(in: size, scale: window) } ?? -1), "
            + "row after install \(page.map { $0.newTabRow(in: size) } ?? -1), stored look row \(stored.row), page shown \(page != nil)"
    }

    /// What the pane shows just before a picture row's Cmd-T, for a failure message: its content view, whether that is a
    /// New Tab page and has painted, and whether a picture (`launchImageView`) shows.
    static func contentState(_ pane: PaneController) -> (view: NSView?, words: String) {
        let view = pane.view.content, page = view as? AgentPaneView
        return (view, "content \(view.map { "\(type(of: $0))@\(UInt(bitPattern: ObjectIdentifier($0).hashValue))" } ?? "none"), a New Tab page \(page?.model.newTab != nil), "
            + "painted \(page?.model.hasPainted ?? false), picture shows \(pane.view.launchImageView != nil)")
    }

    /// After a picture row's frame: whether the kept view is the content from before the key, and the picture's state.
    static func keptAfter(_ pane: PaneController, before: NSView?) -> String {
        "kept is the content before the key \(before != nil && pane.view.paintHold.kept === before), picture shows \(pane.view.launchImageView != nil), "
            + "picture frame \(pane.view.launchImageView.map { "\($0.frame)" } ?? "none")"
    }

    /// Whether a timer goes to sleep on `clock` (the test clock's own 2.5 s wait): false instead of a thrown error, so the
    /// expectation after it names what did not happen.
    static func sleeps(on clock: ManualClock) async -> Bool {
        do { try await clock.waitForSleeper() } catch { return false }
        return true
    }

    /// Returns when the scheduler's next frame showed what waited for it.
    static func frame(_ services: AppServices) async {
        let probe = FrameProbe()
        await withCheckedContinuation { (shown: CheckedContinuation<Void, Never>) in
            probe.onShow = { shown.resume() }
            services.presentation.setNeedsShowSelected(probe)
        }
    }

    /// A page view that the tab store built or adopted since the setup: its tab's key, if its tab was the pane's
    /// selection then, and what it was then in words (its engine, if its tab is a New Tab page, the selection).
    typealias BuiltPage = (key: String, selected: Bool, note: String)

    /// The app with an empty pool of prewarmed pages, so each New Tab page is made cold. `body` gets the pane that
    /// Cmd-T opens in, its window, and the count of page views built since the setup. `usedPages` false: the setup
    /// does not count the app's New Tab pages as used, for a row whose pages must be ones that the person did not
    /// touch (the first New Tab tab that a pane shows next then takes the view of the app's own first page).
    static func withAnEmptyPool(_ install: String, usedPages: Bool = true,
                                _ body: (AppServices, NSWindow, PaneController, () -> Int) async throws -> Void) async throws {
        try await withThePagesOfAnEmptyPool(install, usedPages: usedPages) { services, window, pane, pages in
            try await body(services, window, pane) { pages().count }
        }
    }

    /// `withAnEmptyPool` with each built page view by its tab, in the order of the builds. `madeAhead` true: the
    /// setup asks the window for its made-ahead workspace before the count, as the hold rows do
    /// (`NewTabHoldMovesItsPageTests.makesItsWorkspaceAhead`). The window makes that workspace as background work at
    /// a time that a row does not fix, with a page view for its New Tab page; a row that counts each page view then
    /// has that one in its count at one run and not at the next.
    static func withThePagesOfAnEmptyPool(_ install: String, usedPages: Bool = true, madeAhead: Bool = false,
                                          _ body: (AppServices, NSWindow, PaneController, @escaping () -> [BuiltPage]) async throws -> Void) async throws {
        try await PasswordManagerRouteTests.withApp { services, _ in
            services.agentTabs.localHost = AgentSessionRef.host(installID: install)
            try #require(services.agentTabs.canHostChat, "this build has no New Tab page")
            let (window, pane) = try await NewTabOpenFramesTests.focusedPane(services)
            let pool = services.newTabSpares, tabs = services.agentTabs
            pool.dropAll()
            pool.makeSpare = { _ in nil }
            // No idle page either: the pane's own first New Tab page counts as used, so the first key's tab does not take its view.
            if usedPages { NewTabOpenFramesTests.useEachNewTabPage(services) }
            if madeAhead {
                let controller = try #require(services.windows.active, "setup: no window")
                try await NewTabHoldMovesItsPageTests.makesItsWorkspaceAhead(controller, services, row: install)
            }
            // Each page view that the tab store builds or adopts tells this; the app's own listener still hears it.
            var pages: [BuiltPage] = [], engines: [String] = []
            let wired = tabs.onPageBuilt
            tabs.onPageBuilt = { key in
                let engine = tabs.existingView(key)?.engineName ?? "no view"
                let kind = tabs.isNewTabPage(key) ? "a New Tab page" : "no New Tab page"
                let isSelected = pane.stripModel.selectedID?.rawValue == key
                let selected = isSelected ? "the pane's selection" : "not the pane's selection"
                pages.append((key: key, selected: isSelected, note: "\(engine), \(kind), \(selected)"))
                engines.append(engine)
                wired?(key)
            }
            defer {
                tabs.onPageBuilt = wired
                pool.makeSpare = nil
                // The run's record of the engine (decision 2026-11-16: each test says the engine that it ran with).
                print("engine-of-test: NewTabPageAtItsFrameTests \(install): \(engines.count) page views made, engines \(engines)")
                print("pages-of-test: NewTabPageAtItsFrameTests \(install): \(pages)")
            }
            try await body(services, window, pane) { pages }
        }
    }

    /// Cmd-T with no prewarmed page: the strip keeps its new cell out until the pane SHOWS the page, in the transaction
    /// that shows it. The page's view comes in at the frame, but under the pane's paint hold, which still draws the
    /// tab before it until the page paints (or its limit). This row read the shown tab key and the strip's cells at the
    /// frame: both change at the view's install, so it passed while the running app drew the new cell over the old tab
    /// for 58 to 71 frames of a cold Cmd-T. It now judges the hold's real release (`PanePaintHold.afterHold`, run in
    /// the transaction that ends the hold): no new cell while the hold keeps the tab before it, the cell at its end.
    /// No check names the new tab by the id that it had at the key: the daemon's reply can give it its final id first.
    /// The new tab is the tab that the pane shows and did not have before the key.
    @Test func theNewTabsCellAndItsPageShowAtOneFrame() async throws {
        try await Self.withAnEmptyPool("cn-page-at-frame-atomic") { services, _, pane, _ in
            Self.dropNewTabPictures()
            let strip = pane.view.stripView
            try #require(strip.window != nil && !strip.isHiddenOrHasHiddenAncestor, "setup: the pane's strip is not shown")
            let had = Set(pane.stripModel.tabs.map(\.id.rawValue))
            let newCells: () -> [String] = { strip.presentedTabIDs.map(\.rawValue).filter { !had.contains($0) } }
            try Self.cmdT(services, pane)
            #expect(pane.currentTabKey.map(had.contains) ?? true, "the cold page showed in the key's own turn")
            #expect(newCells().isEmpty, "the strip showed the new tab's cell at the key, before its page: \(strip.presentedTabIDs)")
            await Self.frame(services)
            let shown = try #require(pane.currentTabKey, "the pane shows no tab at the new tab's frame")
            #expect(!had.contains(shown) && services.agentTabs.isNewTabPage(shown), "the pane does not show the new tab at its frame: \(shown)")
            let page = try #require(pane.view.content, "the pane has no content at the new tab's frame")
            // The probe shows in the drain that made and showed the page, in one turn: the page cannot have painted yet.
            try #require((page as? AgentPaneView)?.model.hasPainted == false, "setup: the new tab's page painted in the turn that made it")
            let kept = try #require(pane.view.paintHold.kept, "setup: the cold page with no picture took no paint hold, so this row judges nothing")
            #expect(newCells().isEmpty, "the strip shows the new tab's cell \(newCells()) while the pane still draws the tab before it (the hold keeps \(type(of: kept)))")
            let atTheEnd = await withCheckedContinuation { (ended: CheckedContinuation<(cells: [String], shown: String?, opaque: Bool)?, Never>) in
                let waits = pane.view.paintHold.afterHold(of: kept) { ended.resume(returning: (newCells(), pane.currentTabKey, page.isOpaqueUpToItsWindow)) }
                if !waits { ended.resume(returning: nil) }
            }
            let end = try #require(atTheEnd, "the hold ended before the row could wait for its end")
            #expect(end.opaque, "the hold ended and the new tab's page is still clear")
            #expect(end.cells.count == 1, "the transaction that shows the page (tab \(end.shown ?? "none")) shows new cells \(end.cells), not the new tab's one cell")
        }
    }

    /// The person's common route: Cmd-T from a terminal tab (native content that shows already), with no prewarmed page
    /// and the last New Tab page's picture held for this pane (its size, appearance, scale, theme and omnibar row): the
    /// pane takes no hold, and in the switch's frame it shows the picture under the row and the strip shows the new tab's
    /// one cell. The New Tab pages count as used before the key, so the key's page is cold (no tab takes their views).
    @Test func aColdNewTabFromATerminalTabShowsThePictureAndItsCellInTheSwitchsFrame() async throws {
        try await Self.withAnEmptyPool("cn-page-at-frame-picture-from-terminal") { services, _, pane, _ in
            try Self.cmdT(services, pane) // a New Tab page in this pane, its omnibar row on: the look of the next one
            await Self.frame(services)
            let shown = try #require(pane.view.content as? AgentPaneView, "setup: the pane shows no New Tab page")
            let strip = pane.view.stripView, host = pane.view.contentHost, size = host.bounds.size
            let frames = AgentPaneNewTabFrame.shared, appearance = pane.view.launchImageAppearance
            let look = try #require(frames.look(in: host, size: size, row: shown.newTabRow(in: size)), "setup: the pane is in no window")
            try #require(look.row > 0 && look.row < size.height, "setup: the New Tab page shows no omnibar row (row \(look.row) in \(size))")
            _ = try await NewTabHoldMovesItsPageTests.terminalTab(in: pane, services)
            NewTabOpenFramesTests.useEachNewTabPage(services)
            let picture = try Self.newTabPicture(size, look)
            Self.dropNewTabPictures()
            frames.store(picture, size: size, appearance: appearance, generation: frames.generation, look: look)
            try #require(frames.image(size: size, appearance: appearance, look: look) === picture, "setup: the store does not give the picture for this pane's look")
            let had = Set(pane.stripModel.tabs.map(\.id.rawValue)), sizeAtKey = host.bounds.size, before = Self.contentState(pane)
            try Self.cmdT(services, pane)
            await Self.frame(services)
            print("row-of-test: NewTabPageAtItsFrameTests cn-page-at-frame-picture-from-terminal: \(Self.rowLine(pane, stored: look))")
            try #require(frames.image(size: size, appearance: appearance, look: look) === picture, "setup: a content change dropped the picture before the frame")
            let new = pane.currentTabKey.flatMap { had.contains($0) ? nil : $0 }
            #expect(new != nil, "the pane does not show the new tab at its frame")
            #expect(pane.view.paintHold.kept == nil, "the pane keeps the terminal tab although the picture is held: \(Self.pictureState(pane, stored: look)); \(Self.sizeState(pane, atKey: sizeAtKey, stored: size)); before the key \(before.words); after the frame \(Self.keptAfter(pane, before: before.view))")
            let image = pane.view.launchImageView
            #expect(image != nil && image?.frame.height == size.height - look.row && (host.isFlipped ? image?.frame.minY == look.row : image?.frame.maxY == host.bounds.maxY - look.row),
                    "the picture does not show under the omnibar row: \(String(describing: image?.frame)) in \(host.bounds), row \(look.row)")
            let cells = strip.presentedTabIDs.map(\.rawValue).filter { !had.contains($0) }
            #expect(cells.count == 1 && cells == [new].compactMap { $0 }, "the strip shows new cells \(cells) in the switch's frame, not the new tab's one cell")
        }
    }

    /// Cmd-T while the pane shows a New Tab page that has not painted (a person reaches it with two fast Cmd-T keys),
    /// with no prewarmed page and the last New Tab page's picture held for this pane (its size, appearance, scale,
    /// theme and omnibar row): the pane takes no hold, and in the switch's frame it shows the picture under the row and
    /// the strip shows the new tab's one cell. The picture is a page's own area, shown the row's height under the top.
    /// The setup closes its own page before the key: a page that never paints (this host) keeps its own hold live.
    @Test func aColdNewTabOverAnUnpaintedNewTabPageShowsThePictureAndItsCellInTheSwitchsFrame() async throws {
        try await Self.withAnEmptyPool("cn-page-at-frame-picture") { services, _, pane, _ in
            try Self.cmdT(services, pane) // a New Tab page in this pane, its omnibar row on: the look of the next one
            await Self.frame(services)
            let shown = try #require(pane.view.content as? AgentPaneView, "setup: the pane shows no New Tab page")
            let setup = try #require(pane.stripModel.selectedID, "setup: the pane selects no tab")
            let strip = pane.view.stripView, host = pane.view.contentHost, size = host.bounds.size
            let frames = AgentPaneNewTabFrame.shared, appearance = pane.view.launchImageAppearance
            let look = try #require(frames.look(in: host, size: size, row: shown.newTabRow(in: size)), "setup: the pane is in no window")
            try #require(look.row > 0 && look.row < size.height, "setup: the New Tab page shows no omnibar row (row \(look.row) in \(size))")
            let picture = try Self.newTabPicture(size, look)
            Self.dropNewTabPictures()
            frames.store(picture, size: size, appearance: appearance, generation: frames.generation, look: look)
            try #require(frames.image(size: size, appearance: appearance, look: look) === picture, "setup: the store does not give the picture for this pane's look")
            // The setup page never paints in this host, so its own hold would still keep the tab before it at the key.
            try await Self.closeSetupPage(setup, services, pane)
            let had = Set(pane.stripModel.tabs.map(\.id.rawValue)), keptBefore = pane.view.paintHold.kept, sizeAtKey = host.bounds.size, before = Self.contentState(pane)
            try Self.cmdT(services, pane)
            await Self.frame(services)
            print("row-of-test: NewTabPageAtItsFrameTests cn-page-at-frame-picture: \(Self.rowLine(pane, stored: look))")
            try #require(frames.image(size: size, appearance: appearance, look: look) === picture, "setup: a content change dropped the picture before the frame")
            let new = pane.currentTabKey.flatMap { had.contains($0) ? nil : $0 }
            #expect(new != nil, "the pane does not show the new tab at its frame")
            #expect(pane.view.paintHold.kept == nil, "the pane keeps the tab before the new one although its picture is held: \(Self.pictureState(pane, stored: look)); \(Self.keptState(pane, before: keptBefore, setupPage: shown)); \(Self.sizeState(pane, atKey: sizeAtKey, stored: size)); before the key \(before.words); after the frame \(Self.keptAfter(pane, before: before.view))")
            let image = pane.view.launchImageView
            #expect(image != nil && image?.frame.height == size.height - look.row && (host.isFlipped ? image?.frame.minY == look.row : image?.frame.maxY == host.bounds.maxY - look.row),
                    "the picture does not show under the omnibar row: \(String(describing: image?.frame)) in \(host.bounds), row \(look.row)")
            let cells = strip.presentedTabIDs.map(\.rawValue).filter { !had.contains($0) }
            #expect(cells.count == 1 && cells == [new].compactMap { $0 }, "the strip shows new cells \(cells) in the switch's frame, not the new tab's one cell")
        }
    }

    /// A cold Cmd-T in a workspace with its own theme, other than its window's. The picture's key was the theme of the
    /// new page itself, which is not in its pane yet at the lookup: it read the app's theme, not the workspace's, so a
    /// picture taken in that workspace was never found (and one of the default theme would have shown there). The key
    /// is now the theme of the pane that shows the page: the picture of this workspace's look shows in the switch's frame.
    /// The setup closes its own page before the key: a page that never paints (this host) keeps its own hold live. The
    /// pane then shows a New Tab page that has not painted (a person reaches it with two fast Cmd-T keys).
    @Test func aColdNewTabOverAnUnpaintedNewTabPageInAThemedWorkspaceFindsThatThemesPicture() async throws {
        try await Self.withAnEmptyPool("cn-page-at-frame-themed") { services, window, pane, _ in
            try Self.cmdT(services, pane) // a New Tab page in this pane, its omnibar row on: the look of the next one
            await Self.frame(services)
            let shown = try #require(pane.view.content as? AgentPaneView, "setup: the pane shows no New Tab page")
            let setup = try #require(pane.stripModel.selectedID, "setup: the pane selects no tab")
            let workspace = try #require(services.windows.active?.workspaceContent, "setup: the window shows no workspace")
            let frames = AgentPaneNewTabFrame.shared, host = pane.view.contentHost, size = host.bounds.size
            let windowTheme = frames.theme(in: try #require(window.contentView, "setup: the window has no content view"))
            let input = ThemeInput(background: ThemeRGB(hex: 0x3A1D2B), foreground: ThemeRGB(hex: 0xFFE6F0), palette: ThemeInput.ghosttyDefault.palette)
            workspace.themeScope.setOverride(ThemeSpec("New Tab picture workspace"), input: input, animated: false)
            defer { workspace.themeScope.setOverride(nil, input: nil, animated: false) }
            let paneTheme = frames.theme(in: host)
            try #require(paneTheme != nil && paneTheme != windowTheme, "setup: the workspace draws with its window's theme (\(paneTheme ?? "none"))")
            let look = try #require(frames.look(in: host, size: size, row: shown.newTabRow(in: size)), "setup: the pane is in no window")
            try #require(look.theme == paneTheme, "setup: the pane's look has theme \(look.theme ?? "none"), not the workspace's")
            let picture = try Self.newTabPicture(size, look)
            Self.dropNewTabPictures()
            let appearance = pane.view.launchImageAppearance
            frames.store(picture, size: size, appearance: appearance, generation: frames.generation, look: look)
            var windowLook = look
            windowLook.theme = windowTheme
            try #require(frames.image(size: size, appearance: appearance, look: windowLook) == nil, "setup: the store gives a picture for the window's theme")
            // The setup page never paints in this host, so its own hold would still keep the tab before it at the key.
            try await Self.closeSetupPage(setup, services, pane)
            try #require(frames.image(size: size, appearance: appearance, look: look) != nil, "setup: the close dropped the workspace theme's picture")
            let had = Set(pane.stripModel.tabs.map(\.id.rawValue)), keptBefore = pane.view.paintHold.kept, sizeAtKey = host.bounds.size, before = Self.contentState(pane)
            try Self.cmdT(services, pane)
            await Self.frame(services)
            let new = pane.currentTabKey.flatMap { had.contains($0) ? nil : $0 }
            #expect(new != nil, "the pane does not show the new tab at its frame")
            #expect(pane.view.paintHold.kept == nil, "the pane keeps the tab before the new one: the lookup did not find the picture of the workspace's theme: \(Self.pictureState(pane, stored: look)); \(Self.keptState(pane, before: keptBefore, setupPage: shown)); \(Self.sizeState(pane, atKey: sizeAtKey, stored: size)); before the key \(before.words); after the frame \(Self.keptAfter(pane, before: before.view))")
            // The store holds only the workspace theme's picture (the window theme's lookup gives none, above).
            #expect(pane.view.launchImageView != nil, "the pane does not show the picture of its workspace's theme in the switch's frame")
        }
    }

    /// Four New Tab keys in one turn of the main thread: no frame comes between them, so no tab but the last is
    /// ever shown, and that one gets its page at the next frame. Then three keys with a frame after each: no page
    /// in a key's own turn, and its page at its frame.
    ///
    /// The count is of each page view that the store builds, for any tab. So the setup asks for the window's
    /// made-ahead workspace first (`madeAhead`): its page view is then made before the count. The row prints the page
    /// views of each frame by their keys, with the made-ahead tab's key, on a pass also (`PAGES AT A FRAME:`), so a
    /// run shows which tab each counted page view was for.
    @Test func aRunOfNewTabKeysInOneTurnMakesNoPageBeforeAFrameAndOneAtMostAfterIt() async throws {
        let row = "cn-page-at-frame-run"
        try await Self.withThePagesOfAnEmptyPool(row, madeAhead: true) { services, _, pane, builds in
            let tabs = services.agentTabs
            let built: () -> Int = { builds().count }
            let pages = Set(tabs.newTabPages.keys)
            for _ in 0..<4 { NewTabPage.open(in: pane, seed: nil) }
            let opened = tabs.newTabPages.keys.filter { !pages.contains($0) }.count
            try #require(opened == 4, "the 4 keys opened \(opened) New Tab pages")
            #expect(built() == 0, "\(built()) page views were made in the keys' own turn, before a frame showed a tab")
            await Self.frame(services)
            let afterTheRun = Self.pagesInWords(builds(), pane, services)
            print("PAGES AT A FRAME: NewTabPageAtItsFrameTests \(row): the one frame after the 4 keys of one turn: \(afterTheRun)")
            // The one tab that the pane has selected gets its page at that frame: not before it and not after it.
            #expect(built() == 1, "\(built()) page views were made for 4 keys of one turn at the one frame after them: \(afterTheRun)")
            #expect(pane.currentTabKey == pane.stripModel.selectedID?.rawValue, "the pane does not show its selected tab")

            // Keys over frames, each from a page that the person used: no page in a key's own turn, and one page at its
            // frame. (From an untouched page the new tab takes that page's view in the key's turn and no page is made:
            // `NewTabHoldMovesItsPageTests`. The frame rule is for a cold page.)
            for index in 1...3 {
                NewTabOpenFramesTests.useEachNewTabPage(services)
                let before = built()
                NewTabPage.open(in: pane, seed: nil)
                #expect(built() == before, "key \(index) of 3 made \(built() - before) page views in its own turn")
                await Self.frame(services)
                let atItsFrame = Self.pagesInWords(Array(builds().dropFirst(before)), pane, services)
                print("PAGES AT A FRAME: NewTabPageAtItsFrameTests \(row): the frame of key \(index) of 3: \(atItsFrame)")
                #expect(built() - before == 1, "key \(index) of 3 had \(built() - before) page views at its frame: \(atItsFrame)")
            }
        }
    }

    /// The tab closes in the turn of its key: no frame showed it, and no page view is made for it. The close gives
    /// the pane's selection back to a tab that the pane had before the key; a page view for THAT tab at the frame is
    /// the frame rule itself and is no fault. So each page view here must be for a tab of the pane: one that the pane
    /// had before the key, or one that the pane had selected when the view was made AND still has after the 2 frames
    /// (the store can give a tab a new key meanwhile). The closed tab was the pane's selection in the key's own turn,
    /// so the selection alone lets no page view pass, and the test asserts first that no page view exists before the
    /// close. The closed tab must not be in the pane again: the pane has as many tabs after the 2 frames as before
    /// the key. The failure names each built page by its tab. The setup asks for the window's made-ahead workspace
    /// first (`madeAhead`): its tab is no tab of the pane, so its page view must not come in this row's count.
    @Test func aNewTabClosedBeforeItsFrameMakesNoPage() async throws {
        try await Self.withThePagesOfAnEmptyPool("cn-page-at-frame-close", madeAhead: true) { services, _, pane, pages in
            let had = pane.stripModel.tabs.map(\.id.rawValue)
            let selectedBefore = pane.stripModel.selectedID?.rawValue ?? "no tab"
            NewTabPage.open(in: pane, seed: nil)
            let made = try #require(pane.stripModel.selectedID, "the open selected no tab")
            try #require(services.agentTabs.isNewTabPage(made.rawValue), "the open did not select its New Tab page")
            try #require(!had.contains(made.rawValue), "the open selected a tab that the pane had before the key")
            #expect(pages().isEmpty, "\(pages().count) page views were made in the key's own turn, before the close: \(pages())")
            pane.close([made])
            #expect(pane.stripModel.selectedID != made, "the closed tab is still the pane's selection")
            let atTheClose = pages().count
            await Self.frame(services)
            let atFrameOne = pages().count
            await Self.frame(services)
            // The run's record, on a pass also: which tab each page view was for, and what the pane has now.
            let built = pages()
            let tabsNow = pane.stripModel.tabs.map(\.id.rawValue)
            let selectedNow = pane.stripModel.selectedID?.rawValue ?? "no tab"
            let shownNow = pane.currentTabKey ?? "no tab"
            var state = "the closed tab \(made.rawValue); the pane's tabs before the key \(had), its selection then \(selectedBefore); "
            state += "page views at the close \(atTheClose), after frame 1 \(atFrameOne), after frame 2 \(built.count): \(built); "
            state += "the pane's tabs now \(tabsNow), its selection \(selectedNow), its shown tab \(shownNow); "
            state += "the made-ahead tab's key \(services.daemon.store.reservedWorkspace?.tabKey ?? "none")"
            print("state-of-test: NewTabPageAtItsFrameTests cn-page-at-frame-close: \(state)")
            #expect(tabsNow.count == had.count, "the pane has \(tabsNow.count) tabs after the close, and had \(had.count) before the key: \(state)")
            let notOfThePane = built.filter { !had.contains($0.key) && !($0.selected && tabsNow.contains($0.key)) }
            #expect(notOfThePane.isEmpty, "\(notOfThePane.count) page views were made for a tab that is not the pane's: \(state)")
        }
    }

    /// A person types at once after Cmd-T. The window's key hold has the key until the page's field is ready; the
    /// hold must not end because the pane shows no tab in the frame before the page's view exists.
    @Test func aKeyTypedBeforeTheFrameWaitsForTheNewTabsField() async throws {
        try await Self.withAnEmptyPool("cn-page-at-frame-key") { services, window, pane, _ in
            let input = services.keyRouter.newTabInputCoordinator
            NewTabPage.open(in: pane, seed: nil)
            try #require(input.isHolding(in: window), "the open began no key hold")
            let key = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                    windowNumber: window.windowNumber, context: nil, characters: "a",
                                                    charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0))
            let held = input.capture(key, in: window)
            #expect(held, "the key typed before the new tab's frame was not held for its field: \(input.log.suffix(4))")
            #expect(input.isHolding(in: window), "the hold ended at that key: \(input.log.suffix(4))")
            await Self.frame(services)
            #expect(!input.log.contains { $0.contains("not owned") }, "the hold ended as not owned: \(input.log.suffix(6))")
            // The held key goes no further than this test: the hold drops it with the page's tab.
            if let shown = pane.currentTabKey { input.drop(tab: shown, in: window) }
        }
    }

    /// Two cold Cmd-Ts in one pane, the second before the first page paints; then a Cmd-T and a switch back before its
    /// page paints. The first page's paint ended its hold, and its end synced the strip, while the second tab still
    /// waited for its frame: the strip showed the second tab's cell over the first tab's page for a frame. At each hold's
    /// end the strip's selected cell must name the tab the pane shows, and that tab's view must show. The hold's clock
    /// is the test's: its limit passes only when the test moves it. Last, the limit passes while the second tab waits for
    /// its frame: the hold of a tab that is no longer selected keeps what shows (it revealed the first page under the
    /// strip's cell of the second tab), and waits one more limit for the second tab's show.
    @Test func aColdNewTabsHoldEndsWithTheStripShowingItsOwnTab() async throws {
        try await Self.withAnEmptyPool("cn-page-at-frame-two-cold") { services, _, pane, _ in
            Self.dropNewTabPictures()
            pane.view.paintHold.clock = ManualClock()
            try Self.cmdT(services, pane)
            await Self.frame(services)
            let kept = try #require(pane.view.paintHold.kept, "setup: the first cold page took no paint hold")
            let first = try #require(pane.view.content as? AgentPaneView, "setup: the pane shows no page at the first tab's frame")
            try Self.cmdT(services, pane)
            let ends = await withCheckedContinuation { (ended: CheckedContinuation<(agrees: Bool, cell: [String], shown: String?)?, Never>) in
                if !pane.view.paintHold.afterHold(of: kept, { ended.resume(returning: Self.stripAgrees(pane)) }) { ended.resume(returning: nil) }
                first.model.markPainted() // the first page paints while the second tab waits for its frame
            }
            let end = try #require(ends, "the hold ended before the row could wait for its end")
            #expect(end.agrees, "a hold ended with the strip's selected cell \(end.cell) while the pane shows \(end.shown ?? "none")")
        }
        try await Self.withAnEmptyPool("cn-page-at-frame-switch-back") { services, _, pane, _ in
            Self.dropNewTabPictures()
            pane.view.paintHold.clock = ManualClock()
            let back = try #require(pane.stripModel.selectedID, "setup: the pane selects no tab")
            try Self.cmdT(services, pane)
            await Self.frame(services)
            let kept = try #require(pane.view.paintHold.kept, "setup: the cold page took no paint hold")
            let ends = await withCheckedContinuation { (ended: CheckedContinuation<(agrees: Bool, cell: [String], shown: String?)?, Never>) in
                if !pane.view.paintHold.afterHold(of: kept, { ended.resume(returning: Self.stripAgrees(pane)) }) { ended.resume(returning: nil) }
                pane.select(back) // back to the tab before, before the page paints
            }
            let end = try #require(ends, "the hold ended before the row could wait for its end")
            #expect(end.agrees && end.shown == back.rawValue, "the switch back ended the hold with the strip's selected cell \(end.cell) while the pane shows \(end.shown ?? "none")")
        }
        // The limit of a hold whose tab is no longer selected (2c4fbec): the second tab must be a cold page of its own, whose
        // show waits for the next frame. From the untouched first page the second key took that page's view in its own turn
        // (`NewTabHoldMovesItsPageTests`): the same view showed under the second tab's id, and the hold owned the selection.
        try await Self.withAnEmptyPool("cn-page-at-frame-limit-elsewhere") { services, _, pane, _ in
            Self.dropNewTabPictures()
            let clock = ManualClock()
            pane.view.paintHold.clock = clock
            try Self.cmdT(services, pane)
            await Self.frame(services)
            let kept = try #require(pane.view.paintHold.kept, "setup: the first cold page took no paint hold")
            try #require(pane.view.content is AgentPaneView, "setup: the pane shows no page at the first tab's frame")
            let armed = await Self.sleeps(on: clock)
            try #require(armed, "setup: the first cold page's hold set no limit on the test's clock")
            NewTabOpenFramesTests.useEachNewTabPage(services) // the person used the first page: the next key makes its own
            let tab = try Self.cmdT(services, pane) // the second tab is the selection; its show waits for its frame
            let atKey = Self.selectionState(pane, kept: kept)
            try #require(pane.currentTabKey != tab.rawValue && !pane.view.paintHold.ownsSelection, "setup: the second tab showed in its key's turn: \(atKey)")
            // No picture is held: a picture of the first page's look made that page stand in at the first limit, and the
            // hold ended there with the strip agreeing (the next block), so this block never reached the second limit.
            var ends: [(agrees: Bool, cell: [String], shown: String?)] = [], atLimit = "not reached"
            try #require(pane.view.paintHold.afterHold(of: kept) { ends.append(Self.stripAgrees(pane)) }, "setup: the hold ended at the second key")
            clock.advance(by: PanePaintHold.limit)
            atLimit = ends.isEmpty ? Self.selectionState(pane, kept: kept) : "ended: \(ends[0])"
            // The hold waits one more limit (a new sleeper on its clock); one that ended at the limit, its page over its
            // picture, has none.
            let waitsAgain = await Self.sleeps(on: clock)
            #expect(ends.isEmpty, "at its limit the hold of a tab that is no longer selected ended: the strip showed \(ends.first?.cell ?? []) while the pane showed \(ends.first?.shown ?? "none")")
            #expect(waitsAgain, "at its limit the hold of a tab that is no longer selected set no second limit (hold ended: \(!ends.isEmpty), kept: \(pane.view.paintHold.kept.map { "\(type(of: $0))" } ?? "none")); at the second key: \(atKey); at the limit: \(atLimit)")
            await Self.frame(services)
            let allAgree = ends.allSatisfy { $0.agrees }
            #expect(allAgree, "a hold ended with the strip's selected cell \(ends.map(\.cell)) while the pane shows \(ends.map { $0.shown ?? "none" })")
        }
        // The same keys with a picture of the first page's look held: at the first limit the page stands in with it and
        // the hold ends there. The strip's selected cell must name the tab the pane shows at that end.
        try await Self.withAnEmptyPool("cn-page-at-frame-limit-picture") { services, _, pane, _ in
            Self.dropNewTabPictures()
            let clock = ManualClock()
            pane.view.paintHold.clock = clock
            try Self.cmdT(services, pane)
            await Self.frame(services)
            let kept = try #require(pane.view.paintHold.kept, "setup: the first cold page took no paint hold")
            let first = try #require(pane.view.content as? AgentPaneView, "setup: the pane shows no page at the first tab's frame")
            let armed = await Self.sleeps(on: clock)
            try #require(armed, "setup: the first cold page's hold set no limit on the test's clock")
            try Self.cmdT(services, pane)
            let frames = AgentPaneNewTabFrame.shared, host = pane.view.contentHost, size = host.bounds.size
            let look = try #require(frames.look(in: host, size: size, row: first.newTabRow(in: size)), "setup: the pane is in no window")
            frames.store(try Self.newTabPicture(size, look), size: size, appearance: pane.view.launchImageAppearance, generation: frames.generation, look: look)
            var ends: [(agrees: Bool, cell: [String], shown: String?)] = []
            try #require(pane.view.paintHold.afterHold(of: kept) { ends.append(Self.stripAgrees(pane)) }, "setup: the hold ended at the second key")
            clock.advance(by: PanePaintHold.limit)
            await Self.frame(services)
            #expect(ends.count == 1, "with the page's picture held the hold did not end once at its limit: \(ends.count) ends")
            let end = try #require(ends.first, "no end of the hold to judge")
            #expect(end.agrees, "the hold ended at its limit with the strip's selected cell \(end.cell) while the pane shows \(end.shown ?? "none")")
        }
    }

    /// The tab closes before its frame, with a key typed for it: the key goes with the tab. It never reaches what
    /// had the keyboard before Cmd-T.
    @Test func aNewTabClosedBeforeItsFrameTakesItsTypedKeyWithIt() async throws {
        try await Self.withAnEmptyPool("cn-page-at-frame-close-key") { services, window, pane, _ in
            let input = services.keyRouter.newTabInputCoordinator
            NewTabPage.open(in: pane, seed: nil)
            let made = try #require(pane.stripModel.selectedID, "the open selected no tab")
            let key = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                    windowNumber: window.windowNumber, context: nil, characters: "a",
                                                    charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0))
            try #require(input.capture(key, in: window), "the key typed before the new tab's frame was not held: \(input.log.suffix(4))")
            pane.close([made])
            #expect(!input.isHolding(in: window), "the hold outlived its closed tab: \(input.log.suffix(4))")
            #expect(input.log.contains { $0.contains("closed before created") }, "the hold did not end with its tab: \(input.log.suffix(6))")
        }
    }
}
