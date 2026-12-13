import Foundation
import Testing
@testable import CmuxMobileModel

/// The Chief "+" menu icon switch: its values are the raw values CmuxConversationUI's
/// `SendMenuIconStyle` parses (that package can't see this one, so the list is mirrored here), and
/// nothing stored keeps today's Messages artwork.
@Suite struct DevSwitchChiefPlusMenuIconsTests {
    @Test func optionsMatchTheMenuStyles() {
        let sw = DevSwitch.chiefPlusMenuIcons
        #expect(sw.key == "devswitch.chief.plusMenuIcons")
        #expect(sw.options.map(\.value) == ["messages", "mono", "tinted", "tiles", "glass", "none"])
        #expect(sw.defaultValue == "messages")
        #expect(DevSwitches.named("chief.plusMenuIcons") != nil)
    }

    @Test func unknownOrMissingKeepsToday() throws {
        let suite = "cmuxMobile.tests.plusMenuIcons.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(DevSwitch.chiefPlusMenuIcons.current(in: defaults) == "messages")
        defaults.set("sparkles", forKey: DevSwitch.chiefPlusMenuIcons.key)
        #expect(DevSwitch.chiefPlusMenuIcons.current(in: defaults) == "messages")
        defaults.set("tiles", forKey: DevSwitch.chiefPlusMenuIcons.key)
        #expect(DevSwitch.chiefPlusMenuIcons.current(in: defaults) == "tiles")
    }
}
