import AppKit
@testable import CmuxNextBrowser
import CmuxNextDesign
import Foundation
import Testing

@MainActor @Suite struct SidePanelHeaderViewCacheTests {
    @Test func cachesStateApplicationIconDecodeAndThemeColors() throws {
        let header = SidePanelHeaderView(frame: NSRect(x: 0, y: 0, width: 300, height: 36))
        var iconDecodes = 0
        var stateApplies = 0
        var colorUpdates = 0
        header.decodeIcon = { _ in
            iconDecodes += 1
            return NSImage(size: NSSize(width: 16, height: 16))
        }
        header.onApplyState = { stateApplies += 1 }
        header.onUpdateColors = { colorUpdates += 1 }

        let iconBase64 = Data([1, 2, 3, 4]).base64EncodedString()
        let first = try #require(CEFSidePanelState(json: """
        {"open":true,"title":"Bookmarks","icon_png":"\(iconBase64)","pin_visible":true,"pinned":false,"open_in_new_tab":false,"more_info":true,"header":{"x":0,"y":0,"width":300,"height":36}}
        """))
        let resized = try #require(CEFSidePanelState(json: """
        {"open":true,"title":"Bookmarks","icon_png":"\(iconBase64)","pin_visible":true,"pinned":false,"open_in_new_tab":false,"more_info":true,"header":{"x":0,"y":0,"width":420,"height":36}}
        """))
        let renamed = try #require(CEFSidePanelState(json: """
        {"open":true,"title":"Reading List","icon_png":"\(iconBase64)","pin_visible":true,"pinned":true,"open_in_new_tab":false,"more_info":true,"header":{"x":0,"y":0,"width":420,"height":36}}
        """))

        header.apply(first)
        #expect(stateApplies == 1)
        #expect(iconDecodes == 1)

        header.apply(resized)
        #expect(stateApplies == 1)
        #expect(iconDecodes == 1)

        header.apply(renamed)
        #expect(stateApplies == 2)
        #expect(iconDecodes == 1)

        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(header)

        header.viewDidChangeEffectiveAppearance()
        let afterLight = colorUpdates
        header.viewDidChangeEffectiveAppearance()
        #expect(colorUpdates == afterLight)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        header.viewDidChangeEffectiveAppearance()
        #expect(colorUpdates > afterLight)
    }
}
