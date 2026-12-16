import Foundation
import Testing
@testable import CmuxMobileArtifacts

/// The Files and Artifacts browser and its previews read this module's catalog: on a German phone the
/// browser's chips ("All 15", "Files", "Folders", "Images"), its detail lines ("Attached") and every
/// preview button were English, because CmuxMobileArtifacts had no catalog and its lookups resolved in
/// the app bundle.
@Suite struct ArtifactsLocalizedTests {
    private static let languages = ["ar", "de", "en", "es", "fr", "ja", "ko", "zh-Hans", "zh-Hant"]

    private func lookup(_ key: String, _ language: String) -> String? {
        guard let path = ArtifactsText.bundle.path(forResource: language, ofType: "lproj"),
              let bundle = Bundle(path: path) else { return nil }
        let value = bundle.localizedString(forKey: key, value: "\u{0}", table: nil)
        return value == "\u{0}" ? nil : value
    }

    @Test func browserIsGerman() {
        #expect(lookup("All %lld", "de") == "Alle %lld")
        #expect(lookup("Folders", "de") == "Ordner")
        #expect(lookup("Images", "de") == "Bilder")
        #expect(lookup("Copy Path", "de") == "Pfad kopieren")
        #expect(lookup("Attached", "de") == "Angehängt")
        #expect(lookup("mobile.artifacts.edited", "de") == "Bearbeitet")
    }

    @Test func previewIsGerman() {
        #expect(lookup("Share or Save", "de") == "Teilen oder sichern")
        #expect(lookup("Wrap lines", "de") == "Zeilen umbrechen")
        #expect(lookup("%lld of %lld", "de") == "%1$lld von %2$lld")
        #expect(lookup("mobile.artifacts.connectToOpen", "de") == "Verbinde dich mit %1$@, um %2$@ zu öffnen.")
    }

    @Test func englishReadsAsBefore() {
        #expect(lookup("All %lld", "en") == "All %lld")
        #expect(lookup("mobile.artifacts.uploadFailedReason", "en") == "Upload failed: %@")
        #expect(ArtifactFilter.images.rawValue == "Images")
    }

    /// Every key the catalog ships has all nine of the app's languages.
    @Test func everyKeyHasEveryLanguage() throws {
        let url = try #require(ArtifactsText.bundle.url(forResource: "en", withExtension: "lproj"))
        let table = try #require(NSDictionary(contentsOf: url.appendingPathComponent("Localizable.strings")) as? [String: String])
        #expect(table.count >= 60)
        for key in table.keys {
            for language in Self.languages {
                #expect(lookup(key, language) != nil, "\(key) has no \(language)")
            }
        }
    }
}
