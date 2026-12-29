@testable import CmuxNextApp
import CmuxNextAgentPane
import CmuxNextDesign
import CmuxNextDesignTokens
import Foundation
import Testing

@MainActor
struct IconFamilyLaunchTests {
    private func launchFamily(_ text: String?) -> IconFamily {
        let url = FileManager.default.temporaryDirectory.appending(path: "icon-family-\(UUID().uuidString).json")
        let read = TunableStore.LaunchRead(fileURL: url, data: text.map { Data($0.utf8) })
        let store = TunableStore()
        let preparedURL = DebugSettingsService.prepareLaunch(read, store: store, applyProcessSideEffects: false)
        #expect(preparedURL == url)
        #expect(store.isActive)
        return IconFamily.tunable.value(in: store)
    }

    @Test func launchReadsTheFamilyFromTheFile() {
        #expect(launchFamily(#"{"version": 1, "values": {"icons.family": "custom"}}"#) == .custom)
    }

    @Test func launchIgnoresAnUnshippedFamily() {
        #expect(launchFamily(#"{"version": 1, "values": {"icons.family": "neko"}}"#) == .pack)
    }

    @Test func noFileOrNoValueIsThePack() {
        #expect(launchFamily(nil) == .pack)
        #expect(launchFamily(#"{"version": 1, "values": {}}"#) == .pack)
    }
}
