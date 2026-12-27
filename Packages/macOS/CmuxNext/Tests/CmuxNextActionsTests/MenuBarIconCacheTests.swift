import AppKit
import Testing
@testable import CmuxNextActions

@MainActor
@Suite struct MenuBarIconCacheTests {
    @Test func cachesAppIconLookupsAndNegativeMissesAcrossMenuOpens() {
        var urlLookups = 0
        var iconLoads = 0
        let cache = MenuBarIconCache(
            resolveAppURL: { bundleID in
                urlLookups += 1
                return bundleID == "com.apple.Safari" ? URL(fileURLWithPath: "/Applications/Safari.app") : nil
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

        // Missing bundle IDs are cached as nil so repeated menu opens do not re-query LaunchServices.
        #expect(cache.appIcon(bundleID: "com.example.Missing", side: 16) == nil)
        #expect(cache.appIcon(bundleID: "com.example.Missing", side: 16) == nil)
        #expect(urlLookups == 2)
        #expect(iconLoads == 1)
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
