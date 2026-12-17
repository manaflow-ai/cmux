#if os(iOS)
import Foundation
import Testing
@testable import CmuxMobileChief

/// Cloud machines' plan rows joined their numbers with an English "of" ("2 of 5", "3.5 of 10" machine hours) under
/// German labels (2026-12-17). The joiner comes from the Chief catalog now; the Linux guard flags the literal form.
@Suite struct CloudPlanCountsLocalizedTests {
    @Test func everyLanguageJoinsTheCounts() throws {
        for language in ["de", "fr", "es", "ar", "ja", "ko", "zh-Hans", "zh-Hant"] {
            let table = try #require(CloudMachinesScreen.catalogBundle.path(forResource: language, ofType: "lproj").flatMap(Bundle.init(path:)), "no \(language).lproj")
            for key in ["mobile.cloud.countOf", "mobile.cloud.hoursOf"] {
                let word = table.localizedString(forKey: key, value: "-", table: nil)
                #expect(word != "-" && word != key, "\(language) has no \(key)")
            }
        }
        let german = try #require(CloudMachinesScreen.catalogBundle.path(forResource: "de", ofType: "lproj").flatMap(Bundle.init(path:)))
        #expect(String(format: german.localizedString(forKey: "mobile.cloud.countOf", value: "-", table: nil), 2, 5) == "2 von 5")
        #expect(String(format: german.localizedString(forKey: "mobile.cloud.hoursOf", value: "-", table: nil), "3,5", "10") == "3,5 von 10")
    }

    @Test func englishIsUnchanged() {
        let active = 2, limit = 5
        #expect(String(localized: "mobile.cloud.countOf", defaultValue: "\(active) of \(limit)", bundle: CloudMachinesScreen.catalogBundle) == "2 of 5")
    }
}
#endif
