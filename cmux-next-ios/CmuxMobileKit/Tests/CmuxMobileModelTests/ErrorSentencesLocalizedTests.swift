import Foundation
import Testing
@testable import CmuxMobileModel

/// The sentences a failure shows when it has none of its own ("Something went wrong. Try again.",
/// offline, slow, and "Can't reach your Mac right now…") were English Strings in every language.
/// They come from the Model catalog now; English is unchanged.
@Suite struct ErrorSentencesLocalizedTests {
    static let keys = ["generic", "offline", "slow", "cantReachMacMoment"].map { "mobile.error.\($0)" } + ["mobile.connection.interrupted"]

    @Test func englishIsUnchanged() {
        #expect(UserFacingError.generic == "Something went wrong. Try again.")
        #expect(UserFacingError.message(URLError(.notConnectedToInternet)) == "You're offline. Connect to the internet and try again.")
        #expect(UserFacingError.message(URLError(.timedOut)) == "The connection is slow right now. Try again.")
        #expect(ConnectionInterrupted.message.hasPrefix("Can't reach your Mac right now."))
    }

    @Test func everySentenceIsTranslated() throws {
        for language in ["de", "fr", "es", "ar", "ja", "ko", "zh-Hans", "zh-Hant"] {
            let path = try #require(UserFacingError.catalogBundle.path(forResource: language, ofType: "lproj"))
            let table = try #require(Bundle(path: path))
            for key in Self.keys {
                let line = table.localizedString(forKey: key, value: "-", table: nil)
                #expect(line != "-" && line != key && !line.hasPrefix("Can't") && !line.hasPrefix("Something"), "\(language) \(key): \(line)")
            }
        }
        let path = try #require(UserFacingError.catalogBundle.path(forResource: "de", ofType: "lproj"))
        let german = try #require(Bundle(path: path))
        #expect(german.localizedString(forKey: "mobile.error.generic", value: "-", table: nil) == "Etwas ist schiefgelaufen. Versuche es erneut.")
    }
}
