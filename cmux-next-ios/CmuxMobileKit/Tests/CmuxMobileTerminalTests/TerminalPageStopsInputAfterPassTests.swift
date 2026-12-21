#if os(iOS) && DEBUG
import Observation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileTerminal

/// 2026-12-14, on a real pair, 5 of 5: a terminal tab holding the keyboard, a tap on the tab's
/// title (the tab drawer opens), and the app hung at 100 % CPU until it was relaunched. The main
/// thread: `TabsScreen.openDrawer` -> `withAnimation` -> SwiftUI's update of the page ->
/// `EmbeddedTerminalControllerView.updateUIViewController` -> the page's user interaction turned
/// off -> UIKit ending the terminal's editing there and then ->
/// `_UIHostingView.canBecomeFirstResponder` reading the view graph that was being updated. The
/// same the other way, 3 of 3: a tab left with the keyboard up and come back to, the page's user
/// interaction turned back on in the update, and UIKit giving the keyboard back inside it.
///
/// The page's update changes no first responder now, in either direction: it changes hit-testing
/// only where that can move no keyboard, and the rest is settled after the pass.
@MainActor
@Suite(.serialized) struct TerminalPageStopsInputAfterPassTests {
    @Test func theTerminalKeepsTheKeyboardThroughThePass() async throws {
        let page = try await TerminalTUIAreaTests.open(.embedded)
        defer { page.close() }
        page.screen.focusTerminal()
        try await TerminalPredictionInputTests.waitUntil(2) { page.screen.surface.isFirstResponder }
        try #require(page.screen.surface.isFirstResponder, "the terminal never took the keyboard")

        let owed = TerminalTabHost.exposeInPass(page.screen.view, false)
        #expect(owed, "nothing is left to settle after the pass, and the page still holds the keyboard")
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

        #expect(TerminalTabHost.exposeInPass(page.screen.view, false))
        #expect(field.isFirstResponder, "the page's update ended its field's editing inside SwiftUI's pass")
        TerminalTabHost.expose(page.screen.view, false)
        #expect(!field.isFirstResponder)
    }

    /// The tabs button, and a tap on the page right behind it: the zoom to the grid took the page
    /// (`TerminalTabHost.prepareCard` turned its taps off) while the finger was still on it, and
    /// the tap ended after. It gave the terminal the keyboard over the grid, where it covered the
    /// grid's Done until the app was left (the tab zoom bench, 2026-12-21: "reset to page: still
    /// on overview", every Done after the first such tap).
    @Test func aTapThatEndsAfterThePageStoppedTakingInputLeavesTheKeyboardDown() async throws {
        let page = try await TerminalTUIAreaTests.open(.embedded)
        defer { page.close() }
        try #require(!page.screen.surface.isFirstResponder)

        TerminalTabHost.expose(page.screen.view, false)
        page.screen.debugTapTerminal()
        try await TerminalPredictionInputTests.waitUntil(0.5) { page.screen.surface.isFirstResponder }
        #expect(!page.screen.surface.isFirstResponder, "a tap the page no longer takes gave the terminal the keyboard")

        // The page given back: the same tap takes the keyboard.
        TerminalTabHost.expose(page.screen.view, true)
        page.screen.debugTapTerminal()
        try await TerminalPredictionInputTests.waitUntil(2) { page.screen.surface.isFirstResponder }
        #expect(page.screen.surface.isFirstResponder, "a tap on a page that takes input left the keyboard down")
    }

    @Test func aPageHoldingNoKeyboardLeavesHitTestingInThePassAndComesBackAfterIt() async throws {
        let page = try await TerminalTUIAreaTests.open(.embedded)
        defer { page.close() }
        try #require(!page.screen.surface.isFirstResponder)
        #expect(!TerminalTabHost.exposeInPass(page.screen.view, false), "turning hit-testing off over no keyboard is owed to after the pass")
        #expect(!page.screen.view.isUserInteractionEnabled, "a page that is a picture still takes taps")
        #expect(page.screen.view.accessibilityElementsHidden)

        // Back on: UIKit gives the keyboard back as it turns user interaction on, so never in the pass.
        #expect(TerminalTabHost.exposeInPass(page.screen.view, true), "nothing is left to settle and the page takes no taps")
        #expect(!page.screen.view.isUserInteractionEnabled, "user interaction came back on inside SwiftUI's pass")
        #expect(!page.screen.view.accessibilityElementsHidden)
        TerminalTabHost.expose(page.screen.view, true)
        #expect(page.screen.view.isUserInteractionEnabled)
    }
}

/// The same through SwiftUI, the way the tab drawer opens: the menu opens with no animation (the
/// page stops taking input), and before SwiftUI has drawn that an animated change to an observed
/// value follows (`chrome.drawerChrome`), which makes SwiftUI run the waiting update at once,
/// inside the change. A suite of its own: on a phone, before the fix, this is the hang itself.
@MainActor
@Suite(.serialized) struct TerminalPageDrawerOpensOverKeyboardTests {
    @Observable final class Chrome {
        var menuOpen = false
        var drawerChrome = 1.0
    }

    /// What a view that reads `chrome.drawerChrome` was last drawn with (the host's Back and Tabs
    /// fade with it, `HostNavigationBarAlpha`).
    final class Drawn { var chrome = 1.0 }

    struct ChromeProbe: UIViewRepresentable {
        let value: Double
        let drawn: Drawn
        func makeUIView(context: Context) -> UIView { UIView() }
        func updateUIView(_ view: UIView, context: Context) { drawn.chrome = value }
    }

    struct Screen: View {
        let host: TerminalTabHost
        let chrome: Chrome
        let drawn: Drawn

        var body: some View {
            let insets = TerminalTUIAreaTests.tabInsets
            TerminalTabPage(host: host, insets: EdgeInsets(top: insets.top, leading: 0, bottom: insets.bottom, trailing: 0),
                            isInteractive: !chrome.menuOpen)
                .background { ChromeProbe(value: chrome.drawerChrome, drawn: drawn) }
        }
    }

    /// Where a first responder of the page changed.
    final class Heard {
        /// Inside the page's update (`TerminalPageHome.inPass`).
        var letGoInThePass: Bool?
        var takenInThePass: Bool?
        /// Inside the change that opened the drawer, before it returned.
        var letGoInsideTheChange: Bool?
        var insideTheChange = false
    }

    @MainActor struct Rig {
        let host: TerminalTabHost
        let chrome: Chrome
        let drawn: Drawn
        let heard: Heard
        let window: UIWindow
        var screen: TerminalViewController { host.controller }

        func close() {
            window.isHidden = true
            window.rootViewController = nil
        }

        /// The drawer's open, as `TabsScreen.openDrawer` makes it.
        func openDrawer() {
            heard.insideTheChange = true
            defer { heard.insideTheChange = false }
            chrome.menuOpen = true
            withAnimation(.easeOut(duration: 0.14)) { chrome.drawerChrome = 0 }
        }

        func closeDrawer() {
            chrome.menuOpen = false
            chrome.drawerChrome = 1
        }

        /// The terminal holds the keyboard, and every change of it from here on is heard.
        func focus() async throws {
            screen.focusTerminal()
            try await TerminalPredictionInputTests.waitUntil(2) { screen.surface.isFirstResponder }
            try #require(screen.surface.isFirstResponder, "the terminal never took the keyboard")
            let controller = screen
            let heard = heard
            let before = controller.surface.onFocusChange
            controller.surface.onFocusChange = { [weak controller] focused in
                let inPass = (controller?.parent as? TerminalPageHome)?.inPass
                if focused {
                    heard.takenInThePass = inPass
                } else {
                    heard.letGoInThePass = inPass
                    heard.letGoInsideTheChange = heard.insideTheChange
                }
                before?(focused)
            }
        }
    }

    static func open() async throws -> Rig {
        let session = TerminalTUIAreaTests.TUISession()
        let model = TerminalModel(session: session, artifactSource: MockArtifactSource(), title: "drawer")
        let host = TerminalTabHost(model: model)
        let chrome = Chrome()
        let drawn = Drawn()
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = UIHostingController(rootView: Screen(host: host, chrome: chrome, drawn: drawn))
        window.makeKeyAndVisible()
        let screen = host.controller
        try await TerminalPredictionInputTests.waitUntil(5) { screen.started }
        try #require(screen.started, "the tab page never started its session")
        try await Task.sleep(for: .milliseconds(300)) // test: the page's first layout passes settle
        return Rig(host: host, chrome: chrome, drawn: drawn, heard: Heard(), window: window)
    }

    @Test func theDrawerOpensOverATerminalHoldingTheKeyboard() async throws {
        let rig = try await Self.open()
        defer { rig.close() }
        try await rig.focus()

        rig.openDrawer()
        try await TerminalPredictionInputTests.waitUntil(3) { !rig.screen.surface.isFirstResponder && !rig.screen.view.isUserInteractionEnabled }
        #expect(rig.heard.letGoInThePass == false, "the terminal's keyboard was let go inside SwiftUI's update of the page (nil: never let go, or the page has no home)")
        #expect(rig.heard.letGoInsideTheChange == false, "the keyboard was let go inside the change of the observed value that ran the update")
        #expect(!rig.screen.surface.isFirstResponder, "the drawer opened and the terminal kept the keyboard")
        #expect(!rig.screen.view.isUserInteractionEnabled, "the page under the drawer still takes taps")
        #expect(rig.screen.view.accessibilityElementsHidden)
        // The bar's controls fade out under the drawer: a view that reads the value is drawn with it.
        try await TerminalPredictionInputTests.waitUntil(3) { rig.drawn.chrome == 0 }
        #expect(rig.drawn.chrome == 0, "a view reading the drawer's chrome kept the value from before the drawer opened")

        // The drawer closes: the page takes input again, after the pass.
        rig.closeDrawer()
        try await TerminalPredictionInputTests.waitUntil(3) { rig.screen.view.isUserInteractionEnabled }
        #expect(rig.screen.view.isUserInteractionEnabled, "the page takes no taps after the drawer closed")
        #expect(!rig.screen.view.accessibilityElementsHidden)
        #expect(rig.heard.takenInThePass != true, "the keyboard was taken back inside SwiftUI's update of the page")
        #expect(rig.drawn.chrome == 1)
    }

    /// A tab left with the keyboard up and come back to. UIKit gives the keyboard back, as user
    /// interaction comes back on, to the responder it took it from when user interaction went off:
    /// here that is done to the page directly, as UIKit's own taking stands in for whichever route
    /// left the page so on the phone.
    @Test func aPageComeBackToTakesTheKeyboardBackAfterThePass() async throws {
        let rig = try await Self.open()
        defer { rig.close() }
        try await rig.focus()

        rig.screen.view.isUserInteractionEnabled = false
        try #require(!rig.screen.surface.isFirstResponder, "UIKit left the keyboard with a view whose user interaction is off")
        rig.chrome.menuOpen = true
        try await Task.sleep(for: .milliseconds(200)) // test: the page's update passes run
        rig.heard.takenInThePass = nil

        rig.chrome.menuOpen = false
        try await TerminalPredictionInputTests.waitUntil(3) { rig.screen.view.isUserInteractionEnabled }
        #expect(rig.screen.view.isUserInteractionEnabled, "the page takes no taps after it was come back to")
        #expect(rig.heard.takenInThePass != true, "the keyboard was taken back inside SwiftUI's update of the page")
    }
}
#endif
