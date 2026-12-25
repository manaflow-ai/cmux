import AppKit
@testable import CmuxNextApp
@testable import CmuxNextDesign
@testable import CmuxNextPalette
import CmuxNextTestSupport
import Testing

@MainActor @Suite(.serialized, .closesItsWindows)
struct PaletteTransientParentAnchorTests {
    private static func onScreenFrame() -> NSRect {
        let origin = NSScreen.main?.visibleFrame.origin ?? .zero
        return NSRect(x: origin.x + 80, y: origin.y + 80, width: 520, height: 380)
    }

    @Test func browserPopupWindowIsRejectedAsImplicitPaletteParentAndFallsBackToActiveMainWindow() throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        services.windows.ordersWindowsIn = false
        let active = try #require(services.windows.openWindow(workspaces: ["palette-popup-fallback"]))
        let mainWindow = try #require(active.window)
        let popup = NSWindow(contentRect: Self.onScreenFrame(), styleMask: .titled, backing: .buffered, defer: true)
        WindowKindRegistry.setKind(.browserPopup, of: popup)
        let popupPage = NSWindow(contentRect: Self.onScreenFrame(), styleMask: .borderless, backing: .buffered, defer: true)
        popup.addChildWindow(popupPage, ordered: .above)
        defer {
            services.palette.hide()
            popup.removeChildWindow(popupPage)
            popupPage.closeAfterTest()
            popup.closeAfterTest()
            for controller in services.windows.controllers { controller.window?.close() }
        }

        let defaultParent = services.palette.defaultParentWindow?()
        #expect(defaultParent === mainWindow, "AppServices must wire palette.defaultParentWindow to the active main window")

        let resolvedFromPopup = PaletteController.resolveParentWindow(
            explicit: nil, keyWindow: popup, mainWindow: nil, defaultParent: defaultParent
        )
        #expect(resolvedFromPopup === mainWindow)

        let resolvedFromPopupPage = PaletteController.resolveParentWindow(
            explicit: nil, keyWindow: popupPage, mainWindow: nil, defaultParent: defaultParent
        )
        #expect(resolvedFromPopupPage === mainWindow)
    }
}
