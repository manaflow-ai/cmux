import AppKit
@testable import CmuxNextDesign
import CmuxNextTestSupport
import Testing

@MainActor @Suite(.closesItsWindows)
struct PopupAndGlassMenuDismissReasonTests {
    private static func drainMainRunLoop() {
        CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue) {}
        _ = CFRunLoopRunInMode(.defaultMode, 0, false)
    }

    @Test func dismissAndCloseReasonFocusRestorationPolicies() {
        #expect(NativePopupDismissReason.escape.restoresPriorFocus)
        #expect(!NativePopupDismissReason.outsideClick.restoresPriorFocus)
        #expect(!NativePopupDismissReason.lostKeys.restoresPriorFocus)
        #expect(!NativePopupDismissReason.window.restoresPriorFocus)

        #expect(GlassMenuCloseReason.escape.restoresPriorFocus)
        #expect(GlassMenuCloseReason.itemPicked.restoresPriorFocus)
        #expect(GlassMenuCloseReason.programmatic.restoresPriorFocus)
        #expect(!GlassMenuCloseReason.outsideClick.restoresPriorFocus)
        #expect(!GlassMenuCloseReason.lostKeys.restoresPriorFocus)
        #expect(!GlassMenuCloseReason.window.restoresPriorFocus)
    }

    @Test(.enabled(if: !NSScreen.screens.isEmpty)) func nativePopupHostRecordsDistinctDismissReasonsAndAppDeactivation() {
        _ = NSApplication.shared
        let frame = NSRect(x: 100, y: 100, width: 420, height: 320)
        let window = NSWindow(contentRect: frame, styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderFrontRegardless()
        defer { window.closeAfterTest() }
        let center = NotificationCenter()
        let panel = NativePopupPanel(identifier: "test.popup")
        let host = NativePopupHost(panel: panel, notificationCenter: center)
        defer { host.closePanel() }

        let anchor = CGRect(x: 160, y: 200, width: 28, height: 28)
        var reasons: [NativePopupDismissReason] = []
        host.onDismiss = { reasons.append(host.dismissReason) }

        #expect(host.show(size: CGSize(width: 140, height: 80), anchor: anchor, in: window, preferred: .below) != nil)
        host.dismiss(.escape)
        #expect(host.dismissReason == .escape)
        #expect(host.dismissalReason == "escape")

        #expect(host.show(size: CGSize(width: 140, height: 80), anchor: anchor, in: window, preferred: .below) != nil)
        host.dismiss(.outsideClick)
        #expect(host.dismissReason == .outsideClick)
        #expect(host.dismissalReason == "outside")

        #expect(host.show(size: CGSize(width: 140, height: 80), anchor: anchor, in: window, preferred: .below) != nil)
        host.dismiss(.lostKeys)
        #expect(host.dismissReason == .lostKeys)

        #expect(host.show(size: CGSize(width: 140, height: 80), anchor: anchor, in: window, preferred: .below) != nil)
        center.post(name: NSApplication.didResignActiveNotification, object: nil)
        Self.drainMainRunLoop()
        #expect(host.dismissReason == .window)
        #expect(reasons == [.escape, .outsideClick, .lostKeys, .window])
    }

    @Test(.enabled(if: !NSScreen.screens.isEmpty)) func glassMenuReportsCloseReasonForProgrammaticPickAndHostDismissals() throws {
        _ = NSApplication.shared
        let frame = NSRect(x: 100, y: 100, width: 420, height: 320)
        let window = NSWindow(contentRect: frame, styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderFrontRegardless()
        let anchor = NSView(frame: NSRect(x: 20, y: 20, width: 28, height: 28))
        window.contentView?.addSubview(anchor)
        defer { window.closeAfterTest() }

        func makeMenu() -> (NSMenu, GlassMenuActionTarget) {
            let target = GlassMenuActionTarget()
            let menu = NSMenu()
            menu.autoenablesItems = false
            let item = menu.addItem(withTitle: "Action", action: #selector(GlassMenuActionTarget.run(_:)), keyEquivalent: "k")
            item.target = target
            return (menu, target)
        }

        // Programmatic close (anchor toggle)
        var reason1: GlassMenuCloseReason?
        let (m1, _) = makeMenu()
        let g1 = GlassMenu(menu: m1)
        g1.onCloseReason = { reason1 = $0 }
        #expect(g1.show(from: anchor, trailing: true))
        g1.close()
        Self.drainMainRunLoop()
        #expect(reason1 == .programmatic)

        // Outside click & lostKeys & escape from host
        for (hostReason, expected): (NativePopupDismissReason, GlassMenuCloseReason) in [
            (.outsideClick, .outsideClick), (.lostKeys, .lostKeys), (.escape, .escape), (.window, .window)
        ] {
            var got: GlassMenuCloseReason?
            let (menu, _) = makeMenu()
            let glass = GlassMenu(menu: menu)
            glass.onCloseReason = { got = $0 }
            #expect(glass.show(from: anchor, trailing: true))
            glass.host.dismiss(hostReason)
            Self.drainMainRunLoop()
            #expect(got == expected)
        }

        // Item picked via shortcut
        var pickedReason: GlassMenuCloseReason?
        let (m2, target) = makeMenu()
        let g2 = GlassMenu(menu: m2)
        g2.onCloseReason = { pickedReason = $0 }
        let key = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
            windowNumber: 0, context: nil, characters: "k", charactersIgnoringModifiers: "k",
            isARepeat: false, keyCode: 0
        ))
        #expect(g2.runKeyEquivalent(key))
        Self.drainMainRunLoop()
        #expect(pickedReason == .itemPicked)
        #expect(target.ran == ["Action"])
    }
}
