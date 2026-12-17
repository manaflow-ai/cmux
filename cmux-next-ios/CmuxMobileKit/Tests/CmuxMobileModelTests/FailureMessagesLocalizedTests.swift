#if canImport(Darwin)
import Foundation
import Testing
@testable import CmuxMobileModel

/// Failure states stored an English sentence (`.failed("Not connected to this Mac.")`) that the view drew as it
/// was: terminal sizing's errors, Settings › Devices' "Added Oct 13", like Settings' sign-in methods and members and the agent chats list, read
/// English on a German phone (2026-12-17). They are catalog lookups now; the Linux guard flags the literal form.
@Suite struct FailureMessagesLocalizedTests {
    @Test func englishIsUnchanged() {
        #expect(HostSizePolicyModel.notTakenMessage == "This Mac's cmux doesn't take sizing changes yet. Update cmux on the Mac.")
    }

    @Test func everyLanguageHasTheSizingErrors() throws {
        let english = try #require(WorkspaceBulkClose.catalogBundle.path(forResource: "en", ofType: "lproj").flatMap(Bundle.init(path:)))
        for language in ["de", "fr", "es", "ar", "ja", "ko", "zh-Hans", "zh-Hant"] {
            let table = try #require(WorkspaceBulkClose.catalogBundle.path(forResource: language, ofType: "lproj").flatMap(Bundle.init(path:)), "no \(language).lproj")
            for key in ["mobile.sizing.notTaken", "mobile.sizing.notConnected", "mobile.devices.addedOn"] {
                let word = table.localizedString(forKey: key, value: "-", table: nil)
                #expect(word != "-" && word != key, "\(language) has no \(key)")
                #expect(word != english.localizedString(forKey: key, value: "-", table: nil), "\(language) \(key) is still English")
            }
        }
        let german = try #require(WorkspaceBulkClose.catalogBundle.path(forResource: "de", ofType: "lproj").flatMap(Bundle.init(path:)))
        #expect(german.localizedString(forKey: "mobile.sizing.notConnected", value: "-", table: nil) == "Nicht mit diesem Mac verbunden.")
        // Settings › Devices under a Mac whose name another Mac shares: "Added Oct 13" was English (2026-12-17).
        #expect(String(format: german.localizedString(forKey: "mobile.devices.addedOn", value: "-", table: nil), "13. Okt.") == "Hinzugefügt am 13. Okt.")
    }
}
#endif
