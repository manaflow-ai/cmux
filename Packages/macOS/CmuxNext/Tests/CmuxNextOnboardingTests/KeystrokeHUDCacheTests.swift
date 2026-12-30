import AppKit
@testable import CmuxNextOnboarding
import Testing

@MainActor @Suite struct KeystrokeHUDCacheTests {
    @Test func keystrokeHUDCachesIdenticalContentUpdates() throws {
        let hud = KeystrokeHUDNSView(frame: NSRect(x: 0, y: 0, width: 320, height: 80))
        hud.setContent(keys: "⌘K", label: "Command Palette")
        let first = try #require(hud.cachedContent)
        #expect(first.keys == "⌘K")
        #expect(first.label == "Command Palette")

        hud.setContent(keys: "⌘K", label: "Command Palette")
        #expect(hud.cachedContent?.keys == "⌘K")

        hud.setContent(keys: "⌘T", label: "New Tab")
        #expect(hud.cachedContent?.keys == "⌘T")
        #expect(hud.cachedContent?.label == "New Tab")
    }
}
