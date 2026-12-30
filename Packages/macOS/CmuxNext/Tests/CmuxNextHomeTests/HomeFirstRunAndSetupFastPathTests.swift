import AppKit
@testable import CmuxNextHome
import CmuxNextIcons
import Testing

@MainActor @Suite struct HomeFirstRunAndSetupFastPathTests {
    @Test func firstRunRowCachesLayoutKeyAcrossUnchangedPasses() throws {
        let row = HomeFirstRunRow(title: "New Chat", icon: .agentChat)
        row.shortcut = "⌘N"
        row.frame = NSRect(x: 0, y: 0, width: 300, height: 28)
        row.layout()
        let key1 = try #require(row.cachedLayoutKey)

        // Repeating layout with unchanged bounds and state reuses cachedLayoutKey.
        row.layout()
        #expect(row.cachedLayoutKey == key1)

        // Changing shortcut invalidates layout on next pass.
        row.shortcut = "⌘⇧N"
        row.layout()
        #expect(row.cachedLayoutKey != key1)
        #expect(row.cachedLayoutKey?.shortcut == "⌘⇧N")
    }

    @Test func onboardingSetupViewCachesFramesAcrossHeightSplitAndLayout() throws {
        let setup = HomeChiefOnboardingSetupView(frame: NSRect(x: 0, y: 0, width: 360, height: 220))
        let h = setup.height(for: 360)
        let cache1 = try #require(setup.cachedFrames)
        #expect(cache1.height == h)

        let s = setup.split(for: 360)
        #expect(setup.cachedFrames?.key == cache1.key)
        #expect(s == cache1.split)

        setup.layout()
        #expect(setup.cachedFrames?.key == cache1.key)

        // Changing scale invalidates cachedFrames.
        setup.applyScale(1.2)
        #expect(setup.cachedFrames == nil)
    }
}
