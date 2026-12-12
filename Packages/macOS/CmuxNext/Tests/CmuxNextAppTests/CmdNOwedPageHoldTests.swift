import AppKit
import CmuxNextActions
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
@testable import CmuxNextDaemon
import Foundation
import Testing

/// A New Workspace key shows the workspace the window made ahead (`WindowController.reservedContent`), and its New Tab
/// page takes the key's context in the key's turn. When that context draws another screen (a folder the page did not
/// wait in), the page owes the frame of that screen (`AgentPaneView.oweNewTabFrame`): it counts as painted, its kept
/// picture of the screen before goes, and a move of it into another pane keeps it out of the pane until it drew. The
/// window showed that workspace in the key's turn as drawn before the key, and the daemon's pane took the page over a
/// few refreshes later: the pane showed its bare ground (the tab row and nothing under it) until the page drew.
///
/// The rule: the window keeps the workspace it showed until the new workspace's page drew its screen (within the
/// window's hold limit). The count: each app frame after the key in which the window keeps nothing, shows the new
/// workspace, and a shown New Tab page in it still owes its frame. It must be 0, for one key and for a burst.
///
/// The page's debt is the test's own: its frames and its folder's trust answer come when the test gives them, after a
/// few frames (well inside the window's hold limit). Each page view here is WebKit (no Chromium host in these tests).
@MainActor @Suite(.serialized, .timeLimit(.minutes(3)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"))
struct CmdNOwedPageHoldTests {
    /// The frame waits and trust reads of an owing page that the test answers.
    @MainActor private final class Debt {
        var frames: [() -> Void] = []
        var trust: [() -> Void] = []

        /// Answers what the page asked: its trust read and its frames, until it owes nothing (or gives up).
        func pay(_ page: AgentPaneView) {
            for _ in 0..<8 where page.owesNewTabFrame || !frames.isEmpty || !trust.isEmpty {
                let (asked, read) = (frames, trust)
                (frames, trust) = ([], [])
                read.forEach { $0() }
                asked.forEach { $0() }
            }
        }
    }

    /// The window with its made-ahead workspace built, whose New Tab page counts as painted and owes a frame the test
    /// answers; `body` gets the window, the page and its debt.
    private static func withAnOwingMadeAheadPage(_ install: String, _ body: (AppServices, WindowController, AgentPaneView, Debt) async throws -> Void) async throws {
        try await PasswordManagerRouteTests.withApp { services, _ in
            services.agentTabs.localHost = AgentSessionRef.host(installID: install)
            try #require(services.agentTabs.canHostChat, "this build has no New Tab page")
            let controller = try #require(services.windows.active, "setup: no window")
            controller.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: controller.window))
            controller.reservedContent.fill()
            try await PasswordManagerRouteTests.until({ controller.reservedContent.ready != nil && services.daemon.store.reservedWorkspace != nil },
                                                      within: .seconds(10), report: { "setup: the window made no workspace ahead" })
            let reserved = try #require(controller.reservedContent.ready)
            // Its pane shows its tab at a frame of its own: the page view comes then.
            try await PasswordManagerRouteTests.until({ !Self.pages(in: reserved.contentView).isEmpty },
                                                      within: .seconds(10), report: { "setup: the made-ahead workspace has no New Tab page view" })
            let page = try #require(Self.pages(in: reserved.contentView).first)
            if !page.model.hasPainted { page.model.markPainted() }
            let debt = Debt()
            page.redraw.nextFrameOverride = { [weak debt] in debt?.frames.append($0) }
            page.model.newTabOwedFrame.trustRead = { [weak debt] in debt?.trust.append($0) }
            page.model.newTabOwedFrame.limit = .seconds(30)
            // The key's folder is another screen than the one the page waited in: it owes that screen's frame.
            page.oweNewTabFrame()
            try #require(page.owesNewTabFrame, "setup: the made-ahead page owes no frame")
            try await body(services, controller, page, debt)
        }
    }

    /// The New Tab page views in `root`, shown or not.
    private static func pages(in root: NSView) -> [AgentPaneView] {
        root.subviews.flatMap { child -> [AgentPaneView] in
            if let page = child as? AgentPaneView { return page.model.newTab == nil ? [] : [page] }
            return pages(in: child)
        }
    }

    /// Whether this frame is bare: the window keeps no workspace, and the one it shows has a shown New Tab page that has
    /// not drawn its screen.
    private static func isBareFrame(_ controller: WindowController) -> Bool {
        guard controller.root.paintHold.kept == nil, let shown = controller.workspaceContent?.contentView, !shown.isHidden, shown.alphaValue > 0 else { return false }
        return pages(in: shown).contains { $0.owesNewTabFrame && !$0.isHiddenOrHasHiddenAncestor }
    }

    /// Counts the bare frames among the next `count` app frames, answering the debt after `payAfter` of them.
    private static func bareFrames(_ count: Int, payAfter: Int?, _ services: AppServices, _ controller: WindowController,
                                   _ page: AgentPaneView, _ debt: Debt, _ log: inout [String]) async -> Int {
        var bare = 0
        for index in 0..<count {
            if index == payAfter { debt.pay(page) }
            await NewTabPageAtItsFrameTests.frame(services)
            let isBare = isBareFrame(controller)
            if isBare { bare += 1 }
            log.append("f\(index)=\(isBare ? "bare" : controller.root.paintHold.kept == nil ? "shown" : "kept")")
        }
        return bare
    }

    @Test func aMadeAheadWorkspaceWhosePageOwesItsFrameShowsNoBarePane() async throws {
        try await Self.withAnOwingMadeAheadPage("cn-cmdn-owed-page-one") { services, controller, page, debt in
            let before = controller.workspaceContent?.contentView
            let work = services.registry.capturingWork {
                _ = services.registry.perform("newTab", invocation: ActionInvocation(origin: .user))
            }
            var log: [String] = []
            let bare = await Self.bareFrames(12, payAfter: 6, services, controller, page, debt, &log)
            let shown = controller.workspaceContent?.contentView
            print("CMD-N OWED PAGE: one key: \(bare) bare frames of 12, the debt answered after frame 6: \(log)")
            #expect(shown !== before, "the key showed no new workspace: \(log)")
            #expect(bare == 0, "\(bare) frames showed the new workspace with a New Tab page that had not drawn its screen: \(log)")
            for task in work { _ = await task.value }
        }
    }

    @Test func aBurstOfKeysFromAnOwingMadeAheadPageShowsNoBarePane() async throws {
        try await Self.withAnOwingMadeAheadPage("cn-cmdn-owed-page-burst") { services, controller, page, debt in
            var log: [String] = [], bare = 0
            var work: [ActionWork] = []
            for key in 1...3 {
                work += services.registry.capturingWork {
                    _ = services.registry.perform("newTab", invocation: ActionInvocation(origin: .user))
                }
                log.append("key\(key)")
                bare += await Self.bareFrames(3, payAfter: nil, services, controller, page, debt, &log)
            }
            bare += await Self.bareFrames(9, payAfter: 3, services, controller, page, debt, &log)
            print("CMD-N OWED PAGE: a burst of 3 keys: \(bare) bare frames of 18, the first page's debt answered after the 12th: \(log)")
            #expect(bare == 0, "\(bare) frames showed a new workspace with a New Tab page that had not drawn its screen: \(log)")
            for task in work { _ = await task.value }
        }
    }
}
