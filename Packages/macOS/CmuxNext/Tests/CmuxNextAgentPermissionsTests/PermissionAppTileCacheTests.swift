import AppKit
@testable import CmuxNextAgentPermissions
import Foundation
import Testing

@MainActor
@Suite
struct PermissionAppTileCacheTests {
    @Test func layoutAndThemeCacheAcrossRepeatedPasses() {
        let tile = PermissionAppTile(appURL: URL(fileURLWithPath: "/Applications/Safari.app"))
        let initialThemeApplies = tile.themeApplyCount
        #expect(initialThemeApplies == 1)

        tile.frame = NSRect(x: 0, y: 0, width: 240, height: 48)
        tile.layout()
        #expect(tile.layoutApplyCount == 1)

        tile.layout()
        tile.layout()
        tile.viewDidChangeEffectiveAppearance()
        #expect(tile.layoutApplyCount == 1)
        #expect(tile.themeApplyCount == initialThemeApplies)

        tile.frame = NSRect(x: 0, y: 0, width: 300, height: 48)
        tile.layout()
        #expect(tile.layoutApplyCount == 2)
    }
}
