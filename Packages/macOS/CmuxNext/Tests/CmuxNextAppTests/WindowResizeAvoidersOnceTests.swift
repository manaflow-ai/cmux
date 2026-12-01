import AppKit
@testable import CmuxNextApp
import CmuxNextDesign
@testable import CmuxNextHome
import CmuxNextSidebar
import CmuxNextTestSupport
import Foundation
import Testing

/// A window resize re-checks the views that keep clear of the traffic lights once, after the layout it causes.
/// Each step of a window corner drag moved the main pane card before the panes in it: the card's move re-checked every
/// avoider (`WindowRootView.onMainPaneMove`, which the root wires to the window's avoiders) while the views in the
/// card still had their old frames. Home's chat column read the lights as moved on every height change and laid out
/// itself and its glass Chats and compose buttons (a SwiftUI render) at its old frame, then again at its new one: about
/// 2 ms of each corner drag step in NIGHTLY's build and in tree (2026-11-27 `sample` of the main thread: 9% of the
/// window's setFrame, 80 samples under `WindowControlsAvoiders.refresh` in `WindowRootView.layout`).
@MainActor @Suite(.serialized, .closesItsWindows)
struct WindowResizeAvoidersOnceTests {
    /// A workspace that lays out its page in its own layout pass, as the layout root lays out its panes: until then the
    /// page keeps the frame it had. A flipped one keeps the page's top on its own top, as Home's split view (an
    /// `NSSplitView`) does: when its top moves, the page moves with it before its layout.
    final class Workspace: NSView {
        let page: NSView
        let keepsPageTop: Bool // not `flipped`: NSView's isFlipped is the Objective-C property `flipped`
        init(page: NSView, flipped: Bool = false) {
            self.page = page
            self.keepsPageTop = flipped
            super.init(frame: .zero)
            page.autoresizingMask = []
            addSubview(page)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { nil }

        override var isFlipped: Bool { keepsPageTop }

        override func layout() {
            super.layout()
            page.frame = bounds
        }
    }

    final class Moves {
        var count = 0
    }

    /// `-[NSView layout]` calls of `type`'s views since launch (`LayoutPassGuard`, by class).
    static func layouts(of type: NSView.Type) -> Int {
        let name = String(describing: type)
        return LayoutPassGuard.shared.passesByClass.reduce(0) { $0 + ($1.viewClass == name ? $1.passes : 0) }
    }

    /// The window's bottom edge goes down 20 pt a step and its top stays, as in a corner drag: the traffic lights do
    /// not move on screen, so Home's chat column lays out once a step and its Chats button moves once (the column is
    /// taller, its buttons stay on the lights' line), never at the old frame first. Both are counted: the column's
    /// layouts are the cost (its glass buttons render at each), and a stale layout that put the button where the final
    /// one puts it again would move it no more than once.
    @Test func aHeightResizeLaysOutTheChatColumnOnceAStep() throws {
        _ = NSApplication.shared
        LayoutPassGuard.shared.install()
        let design = DesignSettings.shared
        let saved = design.titlebar
        defer { design.titlebar = saved }
        design.titlebar = .minimal // the main pane card starts at the window's top: the lights lie over Home's top row
        let model = SidebarModel()
        model.presentation = .hidden
        let root = WindowRootView(sidebar: SidebarContainerView(model: model))
        let window = ShellWindow(contentRect: NSRect(x: 200, y: 200, width: 1000, height: 640),
                                 styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                 backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = true
        defer { window.close() }
        window.contentView = root
        // The card's move re-checks the window's avoiders, as the app wires it (the window controller did, on a base
        // before the root wired it itself): counted, so a step that never moved the card cannot pass.
        let cardMoves = Moves()
        root.onMainPaneMove = { [weak window] in
            cardMoves.count += 1
            WindowControlsAvoiders.refresh(in: window)
        }
        root.sidebar.isHidden = true
        root.sidebarHidden = true
        let column = HomeChatColumnView(content: NSView(), compose: HomeChatComposeButton(label: "New Message"))
        column.showsCompose = true
        root.show(Workspace(page: column))
        root.needsLayout = true
        root.layoutSubtreeIfNeeded()
        window.layoutIfNeeded()
        try #require(window.windowControlsAvoiders.count >= 1, "SETUP: the chat column did not join the window's avoiders")
        try #require(column.homeLightsRow(band: HomeSidebarHeaderLayout.band) != nil,
                     "SETUP: the traffic lights do not lie over the chat column's top row")

        let moves = Moves()
        column.chats.postsFrameChangedNotifications = true
        // global-notice-allow: AppKit posts a view's frame notice on the default center only; this observes one button
        let token = NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: column.chats,
                                                           queue: nil) { _ in
            MainActor.assumeIsolated { moves.count += 1 } // main-proof: AppKit posts a view's frame notice on the main thread
        }
        defer { NotificationCenter.default.removeObserver(token) }

        for step in 1...4 {
            moves.count = 0
            cardMoves.count = 0
            let layoutsBefore = Self.layouts(of: HomeChatColumnView.self)
            var frame = window.frame
            frame.origin.y -= 20
            frame.size.height += 20
            window.setFrame(frame, display: true)
            window.layoutIfNeeded()
            let layouts = Self.layouts(of: HomeChatColumnView.self) - layoutsBefore
            try #require(cardMoves.count >= 1, "SETUP: step \(step) did not move the main pane card")
            #expect(layouts == 1, "step \(step): the chat column laid out \(layouts) times for one resize")
            #expect(moves.count == 1, "step \(step): the Chats button moved \(moves.count) times for one resize")
            let lights = try #require(TrafficLightsLine.restingFrame(in: window), "step \(step): no traffic lights")
            let chats = column.chats.convert(column.chats.bounds, to: nil)
            #expect(abs(chats.midY - lights.midY) <= 1, "step \(step): the Chats button left the lights' line: \(chats) against \(lights)")
        }
    }
}
