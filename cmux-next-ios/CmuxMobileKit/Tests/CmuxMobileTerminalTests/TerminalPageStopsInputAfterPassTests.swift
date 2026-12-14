#if os(iOS) && DEBUG
import Observation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileTerminal

/// 2026-12-14, on a real pair, 5 of 5: a terminal tab holding the keyboard, a tap on the tab's
/// title (the tab drawer opens), and the app hung at 100 % CPU until it was relaunched. The main
/// thread: `TabsScreen.openDrawer` -> `withAnimation` -> SwiftUI's update of the page ->
/// `EmbeddedTerminalControllerView.updateUIViewController` -> `TerminalTabHost.expose` turning the
/// page's user interaction off -> UIKit ending the terminal's editing there and then ->
/// `_UIHostingView.canBecomeFirstResponder` reading the view graph that was being updated.
///
/// The page's update changes no first responder now: a page holding the keyboard keeps its
/// hit-testing through the pass, and the keyboard and the hit-testing go after it.
@MainActor
@Suite(.serialized) struct TerminalPageStopsInputAfterPassTests {
    @Test func theTerminalKeepsTheKeyboardThroughThePass() async throws {
        let page = try await TerminalTUIAreaTests.open(.embedded)
        defer { page.close() }
        page.screen.focusTerminal()
        try await TerminalPredictionInputTests.waitUntil(2) { page.screen.surface.isFirstResponder }
        try #require(page.screen.surface.isFirstResponder, "the terminal never took the keyboard")

        TerminalTabHost.expose(page.screen.view, false, inPass: true)
        #expect(page.screen.surface.isFirstResponder, "the page's update let the terminal's keyboard go inside SwiftUI's pass")
        #expect(page.screen.view.isUserInteractionEnabled, "user interaction went off over a first responder, which ends its editing in the pass")
        #expect(page.screen.view.accessibilityElementsHidden, "the page stayed in accessibility")

        // After the pass.
        TerminalTabHost.expose(page.screen.view, false)
        #expect(!page.screen.surface.isFirstResponder, "the page kept its keyboard after it stopped taking input")
        #expect(!page.screen.view.isUserInteractionEnabled, "the page still takes taps")
    }

    @Test func aFieldInsideThePageKeepsTheKeyboardThroughThePass() async throws {
        let page = try await TerminalTUIAreaTests.open(.embedded)
        defer { page.close() }
        // The composer's place: a text view inside the page's own views.
        let field = UITextView(frame: CGRect(x: 0, y: 200, width: 200, height: 40))
        page.screen.view.addSubview(field)
        try #require(field.becomeFirstResponder(), "the field never took the keyboard")

        TerminalTabHost.expose(page.screen.view, false, inPass: true)
        #expect(field.isFirstResponder, "the page's update ended its field's editing inside SwiftUI's pass")
        TerminalTabHost.expose(page.screen.view, false)
        #expect(!field.isFirstResponder)
    }

    @Test func aPageHoldingNoKeyboardLeavesHitTestingInThePass() async throws {
        let page = try await TerminalTUIAreaTests.open(.embedded)
        defer { page.close() }
        try #require(!page.screen.surface.isFirstResponder)
        TerminalTabHost.expose(page.screen.view, false, inPass: true)
        #expect(!page.screen.view.isUserInteractionEnabled, "a page that is a picture still takes taps")
        #expect(page.screen.view.accessibilityElementsHidden)
        TerminalTabHost.expose(page.screen.view, true, inPass: true)
        #expect(page.screen.view.isUserInteractionEnabled)
        #expect(!page.screen.view.accessibilityElementsHidden)
    }
}

/// The same through SwiftUI, the way the tab drawer opens: the menu opens with no animation (the
/// page stops taking input), and before SwiftUI has drawn that an animated change to an observed
/// value follows (`chrome.drawerChrome`), which makes SwiftUI run the waiting update at once,
/// inside the change. A suite of its own: before the fix this is the hang itself.
@MainActor
@Suite(.serialized) struct TerminalPageDrawerOpensOverKeyboardTests {
    @Observable final class Chrome {
        var menuOpen = false
        var drawerChrome = 1.0
    }

    struct Screen: View {
        let host: TerminalTabHost
        let chrome: Chrome

        var body: some View {
            let insets = TerminalTUIAreaTests.tabInsets
            TerminalTabPage(host: host, insets: EdgeInsets(top: insets.top, leading: 0, bottom: insets.bottom, trailing: 0),
                            isInteractive: !chrome.menuOpen)
                .overlay(alignment: .top) { Color.black.frame(height: 44).opacity(chrome.drawerChrome) }
        }
    }

    @MainActor struct Rig {
        let host: TerminalTabHost
        let chrome: Chrome
        let window: UIWindow
        var screen: TerminalViewController { host.controller }

        func close() {
            window.isHidden = true
            window.rootViewController = nil
        }

        /// The drawer's open, as `TabsScreen.openDrawer` makes it.
        func openDrawer() {
            chrome.menuOpen = true
            withAnimation(.easeOut(duration: 0.14)) { chrome.drawerChrome = 0 }
        }
    }

    static func open() async throws -> Rig {
        let session = TerminalTUIAreaTests.TUISession()
        let model = TerminalModel(session: session, artifactSource: MockArtifactSource(), title: "drawer")
        let host = TerminalTabHost(model: model)
        let chrome = Chrome()
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = UIHostingController(rootView: Screen(host: host, chrome: chrome))
        window.makeKeyAndVisible()
        let screen = host.controller
        try await TerminalPredictionInputTests.waitUntil(5) { screen.started }
        try #require(screen.started, "the tab page never started its session")
        try await Task.sleep(for: .milliseconds(300)) // test: the page's first layout passes settle
        return Rig(host: host, chrome: chrome, window: window)
    }

    @Test func theDrawerOpensOverATerminalHoldingTheKeyboard() async throws {
        let rig = try await Self.open()
        defer { rig.close() }
        rig.screen.focusTerminal()
        try await TerminalPredictionInputTests.waitUntil(2) { rig.screen.surface.isFirstResponder }
        try #require(rig.screen.surface.isFirstResponder, "the terminal never took the keyboard")

        // Where the keyboard was let go: inside the page's update, or after SwiftUI's pass.
        var letGoInThePass: Bool?
        let heard = rig.screen.surface.onFocusChange
        rig.screen.surface.onFocusChange = { focused in
            if !focused {
                letGoInThePass = Thread.callStackSymbols.contains { $0.contains("updateUIViewController") }
            }
            heard?(focused)
        }

        rig.openDrawer()
        try await TerminalPredictionInputTests.waitUntil(3) { !rig.screen.surface.isFirstResponder && !rig.screen.view.isUserInteractionEnabled }
        #expect(letGoInThePass == false, "the terminal's keyboard was let go inside SwiftUI's update of the page (nil: never let go)")
        #expect(!rig.screen.surface.isFirstResponder, "the drawer opened and the terminal kept the keyboard")
        #expect(!rig.screen.view.isUserInteractionEnabled, "the page under the drawer still takes taps")
        #expect(rig.screen.view.accessibilityElementsHidden)

        // The drawer closes: the page takes input again, and the keyboard stays down until asked for.
        rig.chrome.menuOpen = false
        try await TerminalPredictionInputTests.waitUntil(3) { rig.screen.view.isUserInteractionEnabled }
        #expect(rig.screen.view.isUserInteractionEnabled, "the page takes no taps after the drawer closed")
        #expect(!rig.screen.view.accessibilityElementsHidden)
        #expect(!rig.screen.surface.isFirstResponder)
    }
}
#endif
