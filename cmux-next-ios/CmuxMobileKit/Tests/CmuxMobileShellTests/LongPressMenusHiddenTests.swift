import Foundation
import Testing
import CmuxMobileDesign
import CmuxMobileModel

/// Settings' Long-Press Menus is hidden for v1 (UnfinishedFeature.longPressMenus): items the person
/// hid there show again, and come back hidden with the switch on.
@Suite struct LongPressMenusHiddenTests {
    private func defaults() -> UserDefaults {
        let name = "long-press-menus-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @Test func theDesignModuleReadsTheFeaturesSwitch() {
        #expect(CmuxMobileMenuCustomization.switchKey == UnfinishedFeature.longPressMenus.switchKey)
    }

    @Test func hiddenItemsShowWhileThePageIsHidden() {
        let defaults = defaults()
        defaults.set("on", forKey: CmuxMobileMenuCustomization.switchKey)
        CmuxMobileMenuCustomization.setShown(false, "workspaceRow.rename", defaults)
        #expect(!CmuxMobileMenuCustomization.isShown("workspaceRow.rename", defaults))

        defaults.set("off", forKey: CmuxMobileMenuCustomization.switchKey)
        #expect(CmuxMobileMenuCustomization.hidden(defaults).isEmpty)
        #expect(CmuxMobileMenuCustomization.isShown("workspaceRow.rename", defaults))

        defaults.removeObject(forKey: CmuxMobileMenuCustomization.switchKey)
        #expect(CmuxMobileMenuCustomization.isShown("workspaceRow.rename", defaults), "off by default")

        // The choice is kept for when the page comes back.
        defaults.set("on", forKey: CmuxMobileMenuCustomization.switchKey)
        #expect(CmuxMobileMenuCustomization.hidden(defaults) == ["workspaceRow.rename"])
    }
}
