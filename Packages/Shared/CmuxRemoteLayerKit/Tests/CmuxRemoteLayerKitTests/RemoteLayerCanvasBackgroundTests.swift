import AppKit
import Testing
@testable import CmuxRemoteLayerKit
import CmuxRemoteLayerWire

// A borderless window that is never shown (no NSApplication, no CAContext).

@Suite("The canvas under a helper's view")
@MainActor
struct RemoteLayerCanvasBackgroundTests {
    static let dark = RemoteLayerMessage.Appearance(dark: true, background: "#204060", foreground: "#ffffff", accent: "#0080ff")

    @Test("the canvas is clear, so glass in the view samples cmux's pane background")
    func clearByDefault() {
        let surface = RemoteLayerSurface(view: NSView())
        surface.apply(Self.dark)
        #expect(surface.canvas.layer?.backgroundColor == nil)
    }

    @Test("an app's own backgroundColor still paints the canvas")
    func appColorPaints() {
        let surface = RemoteLayerSurface(view: NSView())
        surface.backgroundColor = .red
        #expect(surface.canvas.layer?.backgroundColor == NSColor.red.cgColor)
    }
}
