#if canImport(Darwin)
import Foundation
import Testing
@testable import CmuxMobileTransport

/// An upload's failure sentences ("Couldn't read report.pdf on this iPhone.", "The connection dropped before
/// report.pdf was sent.") were English literals shown on the attachment chip of a German phone (2026-12-17), as
/// were the composers' "Couldn't read …" and Live's "Connect to Studio to send …". They are catalog lookups now.
@Suite struct UploadFailuresLocalizedTests {
    @Test func englishIsUnchanged() {
        #expect(LinkUpload.unreadable("report.pdf").message == "Couldn't read report.pdf on this iPhone.")
        #expect(LinkUpload.unreadable("report.pdf").code == "unreadable")
    }

    @Test func everyLanguageHasTheSentences() throws {
        let bundle = LinkError.catalogBundle
        for language in ["de", "fr", "es", "ar", "ja", "ko", "zh-Hans", "zh-Hant"] {
            let table = try #require(bundle.path(forResource: language, ofType: "lproj").flatMap(Bundle.init(path:)), "no \(language).lproj")
            for key in ["mobile.upload.unreadable", "mobile.upload.dropped", "mobile.upload.closed"] {
                let word = table.localizedString(forKey: key, value: "-", table: nil)
                #expect(word != "-" && word != key, "\(language) has no \(key)")
            }
        }
        let german = try #require(bundle.path(forResource: "de", ofType: "lproj").flatMap(Bundle.init(path:)))
        #expect(String(format: german.localizedString(forKey: "mobile.upload.unreadable", value: "-", table: nil), "report.pdf")
            == "report.pdf konnte auf diesem iPhone nicht gelesen werden.")
    }
}
#endif
