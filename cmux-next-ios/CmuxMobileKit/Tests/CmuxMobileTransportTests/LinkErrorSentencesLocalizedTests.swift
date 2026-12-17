import Foundation
import Testing
@testable import CmuxMobileTransport

/// A link failure's sentence ("Your Mac didn't allow this iPhone…", "Your session expired. Sign in
/// again.", the Tailscale lines, the timeout) was an English String in every language. They come
/// from the Transport catalog now; English is unchanged.
@Suite struct LinkErrorSentencesLocalizedTests {
    static let keys = ["notAdmitted", "offline", "unauthorized", "tailscaleOffPhone", "tailscaleOffMac",
                       "tailscaleUnreachable", "tailscaleNoAnswer", "tailscaleUnsupported", "timeout", "generic"].map { "mobile.link.\($0)" }

    @Test func englishIsUnchanged() {
        #expect(LinkError(code: "not_admitted", message: "").errorDescription
            == "Your Mac didn't allow this iPhone. Allow it on your Mac, then try again.")
        #expect(LinkError(code: LinkError.unauthorized, message: "").errorDescription == "Your session expired. Sign in again.")
        #expect(LinkError.timeoutSentence == "Can't reach your Mac right now. Make sure it's awake and cmux is open, then try again.")
    }

    @Test func everySentenceIsTranslated() throws {
        for language in ["de", "fr", "es", "ar", "ja", "ko", "zh-Hans", "zh-Hant"] {
            let path = try #require(LinkError.catalogBundle.path(forResource: language, ofType: "lproj"))
            let table = try #require(Bundle(path: path))
            for key in Self.keys {
                let line = table.localizedString(forKey: key, value: "-", table: nil)
                #expect(line != "-" && line != key && !line.hasPrefix("Your ") && !line.hasPrefix("Can't") && !line.hasPrefix("Something"), "\(language) \(key): \(line)")
            }
        }
    }
}
