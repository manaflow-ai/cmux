import CmuxNextBrowser
@testable import CmuxNextApp
import CmuxNextSettings
import Testing

/// cmux.json `browser.links.*` reaches both engines by name (`BrowserLinkClickMapping.init(_:)`): every choice must
/// name a browser action, or a click mapped to it would load in the current tab.
struct BrowserLinkClickSettingMappingTests {
    @Test func everyChoiceNamesABrowserAction() {
        for choice in BrowserLinkClickSetting.Action.allCases {
            var setting = BrowserLinkClickSetting()
            setting.shiftClick = choice
            #expect(BrowserLinkClickMapping(setting).shiftClick.rawValue == choice.rawValue, "\(choice) maps to another action")
        }
    }
}
