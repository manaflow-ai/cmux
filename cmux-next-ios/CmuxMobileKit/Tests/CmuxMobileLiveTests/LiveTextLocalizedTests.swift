#if canImport(Darwin)
import CmuxConversationCore
import Foundation
import Testing
@testable import CmuxMobileLive

/// CmuxMobileLive looked 80 sentences up with no catalog of its own, so a German phone read "This Mac's
/// identity changed…", "Nobody answered on the Mac in time…", "This was already answered." and "3 Photos" in
/// English. They come from the module's catalog now; English is unchanged.
@MainActor @Suite struct LiveTextLocalizedTests {
    static func table(_ language: String) throws -> Bundle {
        let path = try #require(LiveText.catalogBundle.path(forResource: language, ofType: "lproj"), "no \(language).lproj")
        return try #require(Bundle(path: path))
    }

    @Test func englishIsUnchanged() {
        #expect(LinkPairing.identityChanged.hasPrefix("This Mac's identity changed, so this "))
        let photos = (0..<3).map { ConversationAttachment(id: "p\($0)", kind: .image, width: 1, height: 1, url: nil) }
        #expect(PushSnapshots.attachmentLabel(photos) == "3 Photos")
        #expect(PushSnapshots.attachmentLabel(Array(photos.prefix(1))) == "Photo")
    }

    @Test func everySentenceIsTranslated() throws {
        let english = try Self.table("en")
        let keys = try #require(NSDictionary(contentsOfFile: english.bundlePath + "/Localizable.strings") as? [String: String]).keys
        #expect(keys.count >= 60)
        for language in ["de", "fr", "es", "ar", "ja", "ko", "zh-Hans", "zh-Hant"] {
            let table = try Self.table(language)
            for key in keys {
                let line = table.localizedString(forKey: key, value: "-", table: nil)
                #expect(line != "-" && line != key, "\(language) has no \(key)")
            }
        }
        let german = try Self.table("de")
        #expect(german.localizedString(forKey: "mobile.live.reply.alreadyAnswered", value: "-", table: nil) == "Das wurde bereits beantwortet.")
        let photos = german.localizedString(forKey: "mobile.live.attachment.photos", value: "-", table: nil)
        #expect(String.localizedStringWithFormat(photos, 3) == "3 Fotos")
    }
}
#endif
