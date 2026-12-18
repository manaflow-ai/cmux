import AppKit
@testable import CmuxNextBrowser
import CmuxNextTestSupport
import ObjectiveC
import os
import Testing

/// https://github.com/manaflow-ai/cmux/issues/45785: a chat's content vanished while it loaded or its agent
/// worked, and the window's glass showed through. A hosted page's input window (`CefNSWindow`, a child window of
/// the cmux window) flipped to occluded on its own while the cmux window stayed visible (516 of 528 sub-second page
/// hides in a NIGHTLY's flicker ring). Chromium reads that window's own `isOnActiveSpace` and `occlusionState` on
/// the flip (`NativeWidgetNSWindowBridge::OnSpaceActivationMayHaveChanged`) and set the page's compositor invisible,
/// which dropped its pixels until a busy renderer drew again.
///
/// The stand-in page window answers what AppKit answered for the occluded child (`own*`) and carries the fork's
/// embedded flag; the stand-in parent is the cmux window, visible on the active Space unless a test says otherwise.
@MainActor @Suite(.inTreePagesOff, .closesItsWindows) struct ChromiumPageWindowVisibilityTests {
    class StandInPageWindow: NSWindow {
        var embedded = true
        var shown = false
        var ownOcclusion: NSWindow.OcclusionState = []
        var ownActiveSpace = false
        /// How many times AppKit's own `isOnActiveSpace` was asked: each one is a wait for the window server.
        var asked = 0
        weak var standInParent: NSWindow?
        @objc dynamic func isEmbeddedInParentView() -> Bool { embedded }
        @objc dynamic func containsWebContentsViewCocoa() -> Bool { true }
        override var isVisible: Bool { shown }
        override var occlusionState: NSWindow.OcclusionState { ownOcclusion }
        override var isOnActiveSpace: Bool {
            asked += 1
            return ownActiveSpace
        }
        override var parent: NSWindow? {
            get { standInParent }
            set { standInParent = newValue }
        }
    }

    class StandInParentWindow: NSWindow {
        var state: NSWindow.OcclusionState = .visible
        var activeSpace = true
        var children: [NSWindow] = []
        override var occlusionState: NSWindow.OcclusionState { state }
        override var isOnActiveSpace: Bool { activeSpace }
        override var childWindows: [NSWindow]? { children }
    }

    private static func pageWindowClass() throws -> StandInPageWindow.Type {
        let name = "CmuxTestVisibilityCefNSWindow_\(UInt32.random(in: 0 ... .max))"
        let cls = try #require(objc_allocateClassPair(StandInPageWindow.self, name, 0))
        objc_registerClassPair(cls)
        return try #require(cls as? StandInPageWindow.Type)
    }

    private static let frame = CGRect(x: 0, y: 0, width: 200, height: 100)

    private static func window(of type: StandInPageWindow.Type, style: NSWindow.StyleMask = [.borderless]) throws -> StandInPageWindow {
        let windowType: NSWindow.Type = type
        let window = try #require(windowType.init(contentRect: frame, styleMask: style, backing: .buffered,
                                                  defer: true) as? StandInPageWindow)
        window.isReleasedWhenClosed = false
        return window
    }

    private static func parent(of page: StandInPageWindow) -> StandInParentWindow {
        let parent = StandInParentWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: true)
        parent.isReleasedWhenClosed = false
        parent.children = [page]
        page.standInParent = parent
        return parent
    }

    @Test func anEmbeddedPageStaysOnScreenWhileOnlyItsOwnWindowIsOccluded() throws {
        let cls = try Self.pageWindowClass()
        #expect(ChromiumPageWindowMain.installPageRules(on: cls))
        let page = try Self.window(of: cls)
        let parent = Self.parent(of: page)
        // What Chromium reads on the child's own flip: before, occluded and off the active Space.
        #expect(page.occlusionState.contains(.visible))
        #expect(page.isOnActiveSpace)
        // The cmux window really leaves the screen (minimized, another Space): the page goes too.
        parent.state = []
        parent.activeSpace = false
        ChromiumPageWindowVisibility.invalidateCachedState(for: parent)
        #expect(!page.occlusionState.contains(.visible))
        #expect(!page.isOnActiveSpace)
    }

    @Test func aPageWindowThatIsNotEmbeddedOrHasNoParentKeepsItsOwnAnswer() throws {
        let cls = try Self.pageWindowClass()
        ChromiumPageWindowMain.installPageRules(on: cls)
        let page = try Self.window(of: cls)
        // Not a child window yet (a page before it shows, a detached page).
        #expect(!page.occlusionState.contains(.visible))
        #expect(!page.isOnActiveSpace)
        let parent = Self.parent(of: page)
        page.embedded = false
        #expect(!page.occlusionState.contains(.visible))
        #expect(!page.isOnActiveSpace)
        page.embedded = true
        #expect(page.occlusionState.contains(.visible))
        withExtendedLifetime(parent) {}
    }

    @Test func installingAgainIsHarmless() throws {
        let cls = try Self.pageWindowClass()
        #expect(ChromiumPageWindowVisibility.followParentWindow(cls))
        #expect(ChromiumPageWindowVisibility.followParentWindow(cls))
        let page = try Self.window(of: cls)
        let parent = Self.parent(of: page)
        #expect(page.isOnActiveSpace)
        parent.activeSpace = false
        ChromiumPageWindowVisibility.invalidateCachedState(for: parent)
        #expect(!page.isOnActiveSpace)
    }

    @Test func otherWindowsKeepTheirAnswer() throws {
        ChromiumPageWindowMain.installPageRules(on: try Self.pageWindowClass())
        let page = try Self.window(of: StandInPageWindow.self)
        let parent = Self.parent(of: page)
        #expect(!page.isOnActiveSpace)
        withExtendedLifetime(parent) {}
    }

    /// Chromium reads a window's state only on that window's own notification: the cmux window's flip is passed on
    /// to its embedded page windows, and a page window's own flip to nothing else.
    @Test func theParentsFlipReachesItsEmbeddedPageWindowsOnly() throws {
        let cls = try Self.pageWindowClass()
        ChromiumPageWindowMain.installPageRules(on: cls)
        let page = try Self.window(of: cls)
        let other = try Self.window(of: cls)
        other.embedded = false
        let parent = Self.parent(of: page)
        parent.children.append(other)
        var notified: [ObjectIdentifier] = []
        ChromiumPageWindowVisibility.parentOcclusionChanged(parent) { notified.append(ObjectIdentifier($0)) }
        #expect(notified == [ObjectIdentifier(page)])
        notified.removeAll()
        ChromiumPageWindowVisibility.parentOcclusionChanged(page) { notified.append(ObjectIdentifier($0)) }
        #expect(notified.isEmpty)
    }

    // MARK: - Not on screen as a window: AppKit's yes, asked once and kept

    /// A kept yes with its later turns run by hand, the windows a test gives it, and one of the app's own windows
    /// (titled, no child of another, no page window), whose flips are how a Space change reaches the app.
    @MainActor private final class OffScreen {
        var turns: [@MainActor () -> Void] = []
        var windows: [NSWindow] = []
        var reread: [ObjectIdentifier] = []
        let cmuxWindow: NSWindow
        private(set) lazy var space = ChromiumOffScreenPageSpace(
            later: { [unowned self] work in self.turns.append(work) },
            windows: { [unowned self] in self.windows },
            reread: { [unowned self] window in self.reread.append(ObjectIdentifier(window)) })

        init() {
            cmuxWindow = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
            cmuxWindow.isReleasedWhenClosed = false
        }

        /// The displays change, or the cmux window comes on or leaves the screen.
        func change(display: Bool) {
            if display { space.displaysChanged() } else { space.occlusionChanged(of: cmuxWindow) }
        }

        func runLaterTurns() {
            let due = turns
            turns = []
            for turn in due { turn() }
        }
    }

    /// The in-tree pages of a window: each page's own window is marked embedded, has no parent window and is never
    /// ordered in.
    private static func inTreePages(_ count: Int, of cls: StandInPageWindow.Type, onActiveSpace: Bool = true) throws -> [StandInPageWindow] {
        try (0 ..< count).map { _ in
            let page = try window(of: cls)
            page.ownActiveSpace = onActiveSpace
            return page
        }
    }

    private static func asked(_ pages: [StandInPageWindow]) -> Int { pages.reduce(0) { $0 + $1.asked } }

    /// 2026-12-07: ten main-thread stalls counted while 24 pages opened, each one read of AppKit's
    /// `isOnActiveSpace` for a page window with no parent window. Chromium reads it three times
    /// for a page it creates, seven for one it shows and four for one it hides, and each read waited for the window
    /// server. Now the 24 pages cost one ask between them, and none once the answer is kept.
    @Test func pageWindowsThatAreNotOnScreenAskAppKitOnce() throws {
        let rig = OffScreen()
        let cls = try Self.pageWindowClass()
        #expect(ChromiumPageWindowMain.installPageRules(on: cls, offScreen: rig.space))
        let pages = try Self.inTreePages(24, of: cls)
        for page in pages {
            for _ in 0 ..< 3 + 7 + 4 { #expect(page.isOnActiveSpace) }
        }
        #expect(Self.asked(pages) == 1, "336 reads, one ask")
        #expect(rig.space.keepsYes)
        // Warm: a page shown, hidden and another created ask nothing.
        let later = try Self.inTreePages(1, of: cls)
        for page in pages + later {
            for _ in 0 ..< 3 + 7 + 4 { #expect(page.isOnActiveSpace) }
        }
        #expect(Self.asked(pages + later) == 1)
    }

    /// Only a yes is kept. A no is the answer of the window that asked and of no other, and that window asks again
    /// on its next read: Chromium hides a page on a no, so no page gets one that AppKit did not give its own window.
    @Test func aNoIsTheAskingWindowsOwnAndNeverKept() throws {
        let rig = OffScreen()
        let cls = try Self.pageWindowClass()
        ChromiumPageWindowMain.installPageRules(on: cls, offScreen: rig.space)
        let off = try Self.inTreePages(2, of: cls, onActiveSpace: false)
        for _ in 0 ..< 2 {
            for page in off { #expect(!page.isOnActiveSpace) }
        }
        #expect(Self.asked(off) == 4 && !rig.space.keepsYes, "every read of a no asks AppKit, as before this change")
        let on = try Self.inTreePages(1, of: cls)
        #expect(on[0].isOnActiveSpace && on[0].asked == 1 && rig.space.keepsYes, "the others' no did not reach it")
    }

    /// Once a yes is kept it answers for every page window that is not on screen. For AppKit these windows are alike
    /// (on no Space), so one that would hear a no beside one that hears a yes is not expected. If it happens, the yes
    /// answers until the next drop: a yes hides no page.
    @Test func aKeptYesAnswersForEveryPageWindowThatIsNotOnScreen() throws {
        let rig = OffScreen()
        let cls = try Self.pageWindowClass()
        ChromiumPageWindowMain.installPageRules(on: cls, offScreen: rig.space)
        let on = try Self.inTreePages(1, of: cls)
        let off = try Self.inTreePages(1, of: cls, onActiveSpace: false)
        #expect(on[0].isOnActiveSpace)
        #expect(off[0].isOnActiveSpace && off[0].asked == 0)
    }

    /// A page being created is not marked embedded yet and not visible: the same question, the same kept answer,
    /// before and after the fork's tracker marks it.
    @Test func aPageBeingCreatedReadsTheKeptAnswer() throws {
        let rig = OffScreen()
        let cls = try Self.pageWindowClass()
        ChromiumPageWindowMain.installPageRules(on: cls, offScreen: rig.space)
        let page = try Self.window(of: cls)
        page.embedded = false
        page.ownActiveSpace = true
        for _ in 0 ..< 3 { #expect(page.isOnActiveSpace) }
        #expect(page.asked == 1)
        page.embedded = true
        for _ in 0 ..< 7 { #expect(page.isOnActiveSpace) }
        #expect(page.asked == 1)
    }

    /// A page window on screen is on a Space of its own or its parent's: a window of its own (undocked DevTools, a
    /// popup) asks AppKit on every read, and a child of the cmux window follows the cmux window. Neither reads the
    /// kept answer.
    @Test func aPageWindowOnScreenNeverReadsTheKeptAnswer() throws {
        let rig = OffScreen()
        let cls = try Self.pageWindowClass()
        ChromiumPageWindowMain.installPageRules(on: cls, offScreen: rig.space)
        rig.space.heard(true, by: nil)
        let own = try Self.window(of: cls)
        own.embedded = false
        own.shown = true
        for _ in 0 ..< 4 { #expect(!own.isOnActiveSpace) }
        #expect(own.asked == 4)
        let child = try Self.window(of: cls)
        let parent = Self.parent(of: child)
        parent.activeSpace = false
        defer { ChromiumPageWindowVisibility.invalidateCachedState(for: parent) }
        #expect(!child.isOnActiveSpace)
        #expect(child.asked == 0)
        #expect(rig.space.keepsYes, "and neither changes it")
    }

    /// What can change the answer for a window nobody sees: one of the app's own windows coming on or leaving the
    /// screen (a Space change, a minimize, a cover) and the displays changing. Each costs one ask, and the later
    /// turn's check finds the answer it had: no page window is told anything.
    @Test(arguments: [false, true]) func aWindowOrDisplayChangeAsksAppKitOnceAgain(display: Bool) throws {
        let rig = OffScreen()
        let cls = try Self.pageWindowClass()
        ChromiumPageWindowMain.installPageRules(on: cls, offScreen: rig.space)
        let pages = try Self.inTreePages(4, of: cls)
        rig.windows = pages
        for page in pages { #expect(page.isOnActiveSpace) }
        #expect(Self.asked(pages) == 1)
        rig.change(display: display)
        #expect(!rig.space.keepsYes)
        #expect(rig.turns.count == 1)
        rig.runLaterTurns()
        #expect(Self.asked(pages) == 2, "the check is the one ask")
        for page in pages {
            for _ in 0 ..< 7 { #expect(page.isOnActiveSpace) }
        }
        #expect(Self.asked(pages) == 2)
        #expect(rig.reread.isEmpty)
    }

    /// Only one of the app's own windows says anything about the Space: titled, no child of another window, no page
    /// window. A page window's own flip (a page hidden or shown, an undocked DevTools window, the reread below) or a
    /// window without a title bar (a menu, a hover card) leaves the answer kept, so a page shown or hidden still asks
    /// nothing. The flips arrive as the app gets them, through the pass over every window's occlusion change.
    @Test func onlyTheAppsOwnWindowsDropTheKeptAnswer() throws {
        let rig = OffScreen()
        let cls = try Self.pageWindowClass()
        ChromiumPageWindowMain.installPageRules(on: cls, offScreen: rig.space)
        let page = try Self.window(of: cls)
        page.ownActiveSpace = true
        #expect(page.isOnActiveSpace)
        let child = try Self.window(of: cls)
        let parent = Self.parent(of: child)
        defer { ChromiumPageWindowVisibility.invalidateCachedState(for: parent) }
        let devTools = try Self.window(of: cls, style: [.titled])
        devTools.embedded = false
        devTools.shown = true
        let menu = NSWindow(contentRect: Self.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        menu.isReleasedWhenClosed = false
        for window in [page, child, devTools, menu] {
            ChromiumPageWindowVisibility.parentOcclusionChanged(window, offScreen: rig.space) { _ in }
            #expect(rig.space.keepsYes && rig.turns.isEmpty, "\(type(of: window)) \(window.styleMask.rawValue)")
        }
        var notified: [ObjectIdentifier] = []
        ChromiumPageWindowVisibility.parentOcclusionChanged(parent, offScreen: rig.space) { notified.append(ObjectIdentifier($0)) }
        #expect(!rig.space.keepsYes && rig.turns.count == 1)
        #expect(notified == [ObjectIdentifier(child)], "and its embedded page windows hear of it as before")
        // Without a kept answer to tell, the pass is what it was.
        ChromiumPageWindowVisibility.parentOcclusionChanged(parent) { notified.append(ObjectIdentifier($0)) }
        #expect(notified.count == 2 && rig.turns.count == 1)
    }

    /// Chromium hears of a Space change on its own, once a page window, before or after the app's windows change.
    /// One that hears first reads the yes of the Space before. When the window that gave the yes now hears no, every
    /// off-screen page window is told to read again, and no other window is. Each then asks for itself: a no is not
    /// kept.
    @Test func aChangedAnswerReachesThePageWindowsThatReadBeforeItWasDropped() throws {
        let rig = OffScreen()
        let cls = try Self.pageWindowClass()
        ChromiumPageWindowMain.installPageRules(on: cls, offScreen: rig.space)
        let pages = try Self.inTreePages(3, of: cls)
        for page in pages { #expect(page.isOnActiveSpace) }
        let child = try Self.window(of: cls)
        let parent = Self.parent(of: child)
        defer { ChromiumPageWindowVisibility.invalidateCachedState(for: parent) }
        let own = try Self.window(of: cls)
        own.embedded = false
        own.shown = true
        var all: [NSWindow] = pages
        all += [child, own, parent, rig.cmuxWindow]
        rig.windows = all
        // The cmux window's Space is left: AppKit now says no. Chromium's observer for the first page runs before the
        // cmux window's flip, and reads the answer of the Space before.
        for page in pages { page.ownActiveSpace = false }
        #expect(pages[0].isOnActiveSpace, "the kept yes, read one notification early")
        rig.change(display: false)
        #expect(rig.reread.isEmpty, "nothing in the flip's own turn")
        rig.runLaterTurns()
        #expect(!rig.space.keepsYes)
        #expect(Set(rig.reread) == Set(pages.map { ObjectIdentifier($0) }))
        #expect(rig.reread.count == 3)
        #expect(Self.asked(pages) == 2, "one ask before the change, one after, whoever read first")
        for page in pages { #expect(!page.isOnActiveSpace) }
        #expect(Self.asked(pages) == 5, "each window told to read again asks for itself")
    }

    /// The check after a drop asks the window that gave the yes, so another window's standing no (should AppKit give
    /// one) is not taken for a change: nobody is told to read again while that window still hears yes.
    @Test func theCheckAsksTheWindowThatGaveTheYes() throws {
        let rig = OffScreen()
        let cls = try Self.pageWindowClass()
        ChromiumPageWindowMain.installPageRules(on: cls, offScreen: rig.space)
        let no = try Self.inTreePages(1, of: cls, onActiveSpace: false)
        let yes = try Self.inTreePages(1, of: cls)
        rig.windows = no + yes
        #expect(yes[0].isOnActiveSpace)
        rig.change(display: false)
        rig.runLaterTurns()
        #expect(rig.reread.isEmpty && rig.space.keepsYes)
        #expect(no[0].asked == 0 && yes[0].asked == 2)
        // That window gone (closed, or on screen now): the first off-screen page window is asked instead.
        rig.windows = no
        rig.change(display: false)
        rig.runLaterTurns()
        #expect(no[0].asked == 1 && !rig.space.keepsYes)
        #expect(rig.reread == [ObjectIdentifier(no[0])])
    }

    /// A window's flip and a display change in one turn are one check, a change with nothing kept is none, and a page
    /// that asks between a change and its check is the check's ask.
    @Test func changesInOneTurnAreOneCheckAndNoneWithNothingKept() throws {
        let rig = OffScreen()
        let cls = try Self.pageWindowClass()
        ChromiumPageWindowMain.installPageRules(on: cls, offScreen: rig.space)
        let pages = try Self.inTreePages(2, of: cls)
        rig.windows = pages
        rig.change(display: false)
        rig.change(display: true)
        #expect(rig.turns.isEmpty, "nothing was kept, so there is nothing to drop or check")
        for page in pages { #expect(page.isOnActiveSpace) }
        rig.change(display: false)
        rig.change(display: true)
        rig.change(display: false)
        #expect(rig.turns.count == 1)
        rig.runLaterTurns()
        #expect(Self.asked(pages) == 2 && rig.reread.isEmpty)
        // A page shown between the change and its check asks, as it must; the check then asks nothing more.
        rig.change(display: false)
        #expect(pages[1].isOnActiveSpace)
        #expect(Self.asked(pages) == 3)
        rig.runLaterTurns()
        #expect(Self.asked(pages) == 3 && rig.reread.isEmpty && rig.space.keepsYes)
        // Every page closed before the later turn: no window to ask about, nothing asked.
        rig.change(display: false)
        rig.windows = []
        rig.runLaterTurns()
        #expect(Self.asked(pages) == 3 && !rig.space.keepsYes)
    }

    @Test func whichPageWindowsAreNotOnScreen() throws {
        let cls = try Self.pageWindowClass()
        ChromiumPageWindowMain.installPageRules(on: cls)
        let inTree = try Self.window(of: cls)
        #expect(ChromiumPageWindowVisibility.isOffScreenPage(inTree))
        let child = try Self.window(of: cls)
        let parent = Self.parent(of: child)
        #expect(!ChromiumPageWindowVisibility.isOffScreenPage(child))
        let created = try Self.window(of: cls)
        created.embedded = false
        #expect(ChromiumPageWindowVisibility.isOffScreenPage(created))
        created.shown = true
        #expect(!ChromiumPageWindowVisibility.isOffScreenPage(created))
        #expect(!ChromiumPageWindowVisibility.isOffScreenPage(parent), "not a page window")
    }
}
