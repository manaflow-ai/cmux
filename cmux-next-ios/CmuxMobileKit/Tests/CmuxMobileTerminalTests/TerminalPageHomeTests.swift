#if os(iOS) && DEBUG
import CmuxMobileArtifacts
import CmuxMobileDesign
import Observation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileTerminal

/// A terminal tab's controller is one object that every page of the tab shows. On iPhone Duo,
/// unfolding swaps the Workspaces stack for a split view: SwiftUI made the workspace page's
/// representable twice and dropped the extra one last, which took the controller with it, so
/// the page that stayed was black until the tab was opened again. Each page is now a home of
/// its own (`SharedContentHomes`), and a home that goes while it holds the controller hands it
/// to the newest page left.
@MainActor
@Suite(.serialized) struct TerminalPageHomeTests {
    func makeHost() -> TerminalTabHost {
        let model = TerminalModel(session: MockTerminalSession(playsIntro: false), artifactSource: MockArtifactSource(), title: "zsh")
        return TerminalTabHost(model: model)
    }

    @Test func theNewestPageTakesTheTerminal() {
        let host = makeHost()
        let first = TerminalPageHome(host: host)
        host.claimPage(first)
        #expect(host.controller.parent === first)
        let second = TerminalPageHome(host: host)
        host.claimPage(second)
        #expect(host.controller.parent === second)
        #expect(host.controller.view.superview === second.view)
        #expect(first.children.isEmpty)
    }

    @Test func aPageDroppedAfterItsReplacementHandsTheTerminalBack() {
        let host = makeHost()
        let kept = TerminalPageHome(host: host)
        host.claimPage(kept)
        let extra = TerminalPageHome(host: host)
        host.claimPage(extra)
        host.releasePage(extra)
        #expect(host.controller.parent === kept, "the page that stays shows the terminal")
        #expect(host.controller.view.superview === kept.view)
    }

    @Test func aPageThatNoLongerHeldTheTerminalMovesNothing() {
        let host = makeHost()
        let old = TerminalPageHome(host: host)
        host.claimPage(old)
        let new = TerminalPageHome(host: host)
        host.claimPage(new)
        host.releasePage(old)
        #expect(host.controller.parent === new)
    }

    /// A page SwiftUI took out left the controller with no parent and its view still in that page
    /// (the page's view kept on screen a moment for its removal). The next page of the tab took the
    /// controller as its child with its view still there, which UIKit refuses with an exception
    /// (`UIViewControllerHierarchyInconsistency`): the tab bench's app crashed in
    /// `TerminalPageHome.adopt`, at base and at head.
    @Test func aPageTakesTheTerminalWhoseViewAnOldPageStillHolds() throws {
        let host = makeHost()
        let old = TerminalPageHome(host: host)
        let root = UIViewController()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        root.addChild(old)
        root.view.addSubview(old.view)
        old.didMove(toParent: root)
        host.claimPage(old)
        // What a home taken out leaves: the controller has no parent, its view is still in the page.
        let controller = host.controller
        controller.willMove(toParent: nil)
        controller.removeFromParent()
        try #require(controller.parent == nil)
        try #require(controller.view.superview === old.view)

        let new = TerminalPageHome(host: host)
        root.addChild(new)
        root.view.addSubview(new.view)
        new.didMove(toParent: root)
        host.claimPage(new)
        #expect(controller.parent === new, "the new page does not hold the terminal")
        #expect(controller.view.superview === new.view, "the terminal's view stayed in the page that went")
        #expect(old.view.subviews.allSatisfy { $0 !== controller.view })
    }

    @Test func theLastPageGoingLeavesTheTerminalFree() {
        let host = makeHost()
        let only = TerminalPageHome(host: host)
        host.claimPage(only)
        host.releasePage(only)
        // SwiftUI takes the home out next; the controller goes with it, as before.
        #expect(host.controller.parent === only)
    }

    /// The page's light or dark wins over the terminal controller's own style, as it did when SwiftUI
    /// hosted the controller with no home between them. With the controller's dark style in a light
    /// page, the page's top scroll edge drew dark: a 1 px line under the status bar on iPhone.
    @Test func theTerminalTakesThePagesLightOrDark() async throws {
        let host = makeHost()
        let home = TerminalPageHome(host: host)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.overrideUserInterfaceStyle = .light
        window.rootViewController = home
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        host.claimPage(home)
        host.controller.overrideUserInterfaceStyle = .dark
        let controller = host.controller
        try await TerminalPredictionInputTests.waitUntil(5) { controller.traitCollection.userInterfaceStyle == .light }
        #expect(controller.traitCollection.userInterfaceStyle == .light)
        #expect(controller.view.traitCollection.userInterfaceStyle == .light)
        window.overrideUserInterfaceStyle = .dark
        try await TerminalPredictionInputTests.waitUntil(5) { controller.traitCollection.userInterfaceStyle == .dark }
        #expect(controller.traitCollection.userInterfaceStyle == .dark)
        window.overrideUserInterfaceStyle = .light
        try await TerminalPredictionInputTests.waitUntil(5) { controller.traitCollection.userInterfaceStyle == .light }
        #expect(controller.view.traitCollection.userInterfaceStyle == .light)
    }

    @Observable
    @MainActor
    final class Layout {
        var split = false
    }

    struct SwapRoot: View {
        let layout: Layout
        let host: TerminalTabHost

        var body: some View {
            if layout.split {
                NavigationSplitView {
                    Color.clear
                } detail: {
                    NavigationStack { page }
                }
            } else {
                NavigationStack { page }
            }
        }

        var page: some View {
            TerminalTabPage(host: host, insets: EdgeInsets(), isInteractive: true)
        }
    }

    /// The Duo unfold and fold, in a window: the controller stays in the window through each swap.
    @Test func swappingAStackForASplitViewKeepsTheTerminalOnScreen() async throws {
        let host = makeHost()
        let layout = Layout()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 951, height: 669))
        window.rootViewController = UIHostingController(rootView: SwapRoot(layout: layout, host: host))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        try await TerminalPredictionInputTests.waitUntil(5) { host.controller.viewIfLoaded?.window != nil }
        #expect(host.controller.view.window != nil)
        for split in [true, false, true] {
            layout.split = split
            // Let the swap and any extra page SwiftUI makes and drops run their course.
            for _ in 0..<30 {
                window.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(10)) // test: lets the swap settle
            }
            #expect(host.controller.view.window === window, "split \(split): the terminal left the window")
        }
    }
}
#endif
