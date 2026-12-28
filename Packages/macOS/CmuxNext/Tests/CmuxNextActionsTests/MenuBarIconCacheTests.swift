import AppKit
import Testing
@testable import CmuxNextActions

@MainActor
@Suite struct MenuBarIconCacheTests {
    @Test func cachesResolvedAppIconsAndRetriesPreviouslyMissingApps() {
        var urlLookups = 0
        var iconLoads = 0
        var installedLate = false
        let cache = MenuBarIconCache(
            resolveAppURL: { bundleID in
                urlLookups += 1
                if bundleID == "com.apple.Safari" { return URL(fileURLWithPath: "/Applications/Safari.app") }
                if bundleID == "com.example.Late", installedLate { return URL(fileURLWithPath: "/Applications/Late.app") }
                return nil
            },
            loadIcon: { _ in
                iconLoads += 1
                return NSImage(size: NSSize(width: 32, height: 32))
            }
        )

        let first = cache.appIcon(bundleID: "com.apple.Safari", side: 16)
        let second = cache.appIcon(bundleID: "com.apple.Safari", side: 16)
        #expect(first != nil)
        #expect(first === second)
        #expect(urlLookups == 1)
        #expect(iconLoads == 1)

        // Missing bundle IDs are not permanently cached, so an app installed later resolves cleanly.
        #expect(cache.appIcon(bundleID: "com.example.Late", side: 16) == nil)
        installedLate = true
        let late = cache.appIcon(bundleID: "com.example.Late", side: 16)
        #expect(late != nil)
        #expect(urlLookups == 3)
        #expect(iconLoads == 2)
    }

    @Test func cachesSymbolImagesByNameLabelAndPointSize() {
        let cache = MenuBarIconCache()
        let first = cache.symbol(name: "gearshape", label: "Settings", pointSize: 13)
        let second = cache.symbol(name: "gearshape", label: "Settings", pointSize: 13)
        #expect(first != nil)
        #expect(first === second)
        #expect(first?.isTemplate == true)
    }
}
