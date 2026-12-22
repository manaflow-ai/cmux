import AppKit
import CmuxNextDesign
import CmuxNextLayout
import Testing

/// The dock follows the user's theme like the main panes (Austin 2026-12-10): its rim is the theme's pane border color,
/// not the system separator, clicks pass through it, and it goes when the workspace leaves the dock.
@MainActor @Suite
struct DockRimThemeTests {
    private func rim(of view: NSView) -> NSView? {
        view.subviews.first { $0.identifier?.rawValue == "cmux.dock.rim" }
    }

    @Test func aDockedWorkspaceGetsARimInThePaneBorderColorThatPassesClicks() throws {
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 400))
        host.applyDockedWorkspaceChrome(floating: false, docked: true)
        let line = try #require(rim(of: host))
        #expect(line.frame == host.bounds)
        #expect(host.subviews.last === line, "the rim draws above the dock's panes")
        #expect(line.hitTest(NSPoint(x: 150, y: 200)) == nil, "clicks reach the panes under the rim")
        let color = try #require(line.layer?.borderColor.flatMap { NSColor(cgColor: $0) })
        let expected = line.performWithTheme { Palette.paneBorder }
        #expect(color.usingColorSpace(.sRGB) == expected.usingColorSpace(.sRGB), "the rim is the theme's pane border color")
        #expect((line.layer?.borderWidth ?? 0) > 0)
        #expect(host.layer?.borderWidth == 0, "no system separator border on the dock's own layer")

        host.applyDockedWorkspaceChrome(floating: false, docked: true)
        #expect(host.subviews.filter { $0.identifier?.rawValue == "cmux.dock.rim" }.count == 1, "one rim, however often it is placed")
    }

    @Test func theRimGoesWhenTheWorkspaceLeavesTheDock() {
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 400))
        host.applyDockedWorkspaceChrome(floating: true)
        #expect(rim(of: host) != nil, "a floating dock has the rim too")
        host.applyDockedWorkspaceChrome(floating: false, docked: false)
        #expect(rim(of: host) == nil)
        #expect(host.layer?.cornerRadius == 0)
    }

    @Test func floatingWorkspaceKeepsRoundedShadowPathSynchronizedWithBounds() throws {
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 400))
        host.applyDockedWorkspaceChrome(floating: true)
        let initial = try #require(host.layer?.shadowPath)
        #expect(initial.boundingBoxOfPath == CGRect(x: 0, y: 0, width: 300, height: 400))

        host.frame = NSRect(x: 0, y: 0, width: 420, height: 520)
        let resized = try #require(host.layer?.shadowPath)
        #expect(resized.boundingBoxOfPath == CGRect(x: 0, y: 0, width: 420, height: 520))

        // A view configured before receiving non-zero bounds picks up its shadowPath on first resize.
        let deferred = NSView(frame: .zero)
        deferred.applyDockedWorkspaceChrome(floating: true)
        #expect(deferred.layer?.shadowPath == nil)
        deferred.frame = NSRect(x: 0, y: 0, width: 240, height: 320)
        #expect(deferred.layer?.shadowPath?.boundingBoxOfPath == CGRect(x: 0, y: 0, width: 240, height: 320))

        host.applyDockedWorkspaceChrome(floating: false, docked: true)
        #expect(host.layer?.shadowPath == nil)
        host.applyDockedWorkspaceChrome(floating: true)
        #expect(host.layer?.shadowPath?.boundingBoxOfPath == CGRect(x: 0, y: 0, width: 420, height: 520))
        host.applyDockedWorkspaceChrome(floating: false, docked: false)
        #expect(host.layer?.shadowPath == nil)
    }
}
