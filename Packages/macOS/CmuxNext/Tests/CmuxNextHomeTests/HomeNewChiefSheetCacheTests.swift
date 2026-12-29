import AppKit
@testable import CmuxNextHome
import Testing

@MainActor
struct HomeNewChiefSheetCacheTests {
    @Test func cachesBackendHintAcrossRepeatedCallsAndInvalidatesOnChange() {
        let sheet = HomeNewChiefSheet()
        sheet.loadView()
        let baseline = sheet.hintApplyCount
        #expect(baseline == 1)

        // Repeat showHint with unchanged backend and callbacks hits cache.
        sheet.showHint()
        sheet.showHint()
        #expect(sheet.hintApplyCount == baseline)

        // Enabling onCreateOnMachine toggles place options and invalidates cache.
        sheet.onCreateOnMachine = { _, _ in .offline }
        #expect(sheet.hintApplyCount == baseline + 1)

        // Repeat showHint under the new state hits cache.
        sheet.showHint()
        #expect(sheet.hintApplyCount == baseline + 1)

        // Clearing onCreateOnMachine invalidates and hides place options again.
        sheet.onCreateOnMachine = nil
        #expect(sheet.hintApplyCount == baseline + 2)
    }
}
