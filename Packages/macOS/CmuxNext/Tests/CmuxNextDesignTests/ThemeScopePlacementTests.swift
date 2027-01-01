import AppKit
@testable import CmuxNextDesign
import CmuxNextDesignTokens
import CmuxNextTestSupport
import CmuxTheme
import Testing

/// A pane's view goes into its host before the layout puts the host in a window. A host in no scope and no window says
/// nothing about the theme there, so the pane's scope keeps the parent it was made with, never the app's fallback.
@MainActor @Suite(.closesItsWindows) struct ThemeScopePlacementTests {
    private static func room(_ background: UInt32) -> ThemeScope {
        let scope = ThemeScope(level: .room)
        scope.setOverride(ThemeSpec("room-\(background)"), input: ThemeInput(background: ThemeRGB(hex: background), foreground: ThemeRGB(hex: 0xEEEEEE)))
        return scope
    }

    @Test func aRootedViewKeepsItsParentInAContainerWithNoScopeAndNoWindow() {
        let room = Self.room(0x1A2B3C), scope = ThemeScope(level: .workspace, parent: room)
        let pane = NSView(), host = NSView()
        scope.root(pane)
        host.addSubview(pane)

        pane.reparentRootedThemeScope()

        #expect(scope.parent === room)
        #expect(scope.tokens.windowBackground == room.tokens.windowBackground)
    }

    @Test func aRootedViewTakesTheScopeItsContainerIsIn() {
        let made = Self.room(0x1A2B3C), placed = Self.room(0x3C2B1A), scope = ThemeScope(level: .workspace, parent: made)
        let pane = NSView(), host = NSView(), room = NSView()
        scope.root(pane)
        placed.root(room)
        host.addSubview(pane)
        room.addSubview(host)

        pane.reparentRootedThemeScope()

        #expect(scope.parent === placed)
    }

    @Test func aRootedViewTakesItsWindowsScope() {
        let made = Self.room(0x1A2B3C), scope = ThemeScope(level: .workspace, parent: made)
        let pane = NSView(), host = NSView()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.closeAfterTest() }
        scope.root(pane)
        host.addSubview(pane)
        window.contentView?.addSubview(host)

        pane.reparentRootedThemeScope()

        #expect(scope.parent === host.themeScope)
        #expect(scope.parent !== made)
    }
}
