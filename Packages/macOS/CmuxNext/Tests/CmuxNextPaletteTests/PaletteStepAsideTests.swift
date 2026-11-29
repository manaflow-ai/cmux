import AppKit
import CmuxNextActions
@testable import CmuxNextPalette
import Testing

/// Connect to GitHub on the Add project palette's GitHub page opens GitHub's page in the app's sign-in panel, which
/// takes the keys. The palette used to close then, so its page (the chat's Add project) ended. After connecting, the
/// person had to go through the folder menu again to see their repositories (cmux#55104). A pick that opens such a
/// window steps the palette aside: off screen, page and session kept, back on the same page when its window has the
/// keys again. Any other lost keys still close it.
@MainActor
@Suite(.serialized, .closesItsWindows)
struct PaletteStepAsideTests {
    private final class Count { var cancels = 0 }

    private static func open(_ count: Count) -> (PaletteController, NSWindow) {
        _ = NSApplication.shared
        let screen = NSScreen.main?.visibleFrame ?? .zero
        let window = NSWindow(contentRect: NSRect(x: screen.minX + 40, y: screen.minY + 40, width: 800, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        let palette = PaletteController(registry: ActionRegistry.standard(), sources: PaletteSources(), frecencyPersistence: nil)
        palette.show(page: page(count), relativeTo: window)
        return (palette, window)
    }

    private static func page(_ count: Count) -> PalettePageSpec {
        PalettePageSpec(id: "add-project.github", title: "GitHub repository", placeholder: "", providers: [],
                        onCancel: { count.cancels += 1 })
    }

    @Test func aPickThatOpensAWindowStepsAsideAndComesBackOnItsPage() throws {
        let count = Count()
        let (palette, window) = Self.open(count)
        defer { palette.closeForTest(); window.close() }
        try #require(palette.isVisible)
        palette.stepAsideOnNextResign()
        palette.resignedKey()
        #expect(!palette.isVisible && palette.isSteppedAside, "the armed lost keys closed the palette")
        #expect(count.cancels == 0, "stepping aside ended the page: its owner heard a close")
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        #expect(palette.isVisible && !palette.isSteppedAside, "the window's keys did not bring the palette back")
        #expect(palette.model.currentPageID == "add-project.github", "the palette came back on another page")
        #expect(count.cancels == 0)
    }

    @Test func lostKeysWithNoSuchPickStillClose() throws {
        let count = Count()
        let (palette, window) = Self.open(count)
        defer { palette.closeForTest(); window.close() }
        palette.resignedKey()
        #expect(!palette.isVisible && !palette.isSteppedAside)
        #expect(count.cancels == 1, "a click elsewhere did not end the page")
        // An armed step-aside lasts only for the next lost keys, and only for a moment.
        palette.show(page: Self.page(count), relativeTo: window)
        palette.stepAsideOnNextResign(within: -1)
        palette.resignedKey()
        #expect(!palette.isSteppedAside && count.cancels == 2, "an expired arm stepped aside")
    }

    @Test func aStepAsideEndsAsACloseWhenThePaletteIsClosedOrReopened() throws {
        let count = Count()
        let (palette, window) = Self.open(count)
        defer { palette.closeForTest(); window.close() }
        palette.stepAsideOnNextResign()
        palette.resignedKey()
        palette.hide()
        #expect(!palette.isSteppedAside && count.cancels == 1, "closing a stepped-aside palette did not end its page")
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        #expect(!palette.isVisible, "a closed palette came back")

        palette.show(page: Self.page(count), relativeTo: window)
        palette.stepAsideOnNextResign()
        palette.resignedKey()
        palette.show(page: Self.page(count), relativeTo: window)
        #expect(palette.isVisible && !palette.isSteppedAside)
        #expect(count.cancels == 2, "a new open over a stepped-aside page did not end it")
    }
}
