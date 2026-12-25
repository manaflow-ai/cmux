import CmuxHomeCore
import CmuxHomeRender
import Foundation
import Testing

@Suite(.serialized) struct HomeRenderLocalizationTests {
    @Test func useStringsSwitchesLocalizedLookupToProvidedLprojBundle() throws {
        defer { HomeRenderLocalization.useStrings(HomeRenderLocalization.packageStrings) }

        #if canImport(ObjectiveC)
        let base = HomeRenderLocalization.packageStrings
        let enURL = try #require(base.url(forResource: "en", withExtension: "lproj"))
        let deURL = try #require(base.url(forResource: "de", withExtension: "lproj"))
        let enBundle = try #require(Bundle(url: enURL))
        let deBundle = try #require(Bundle(url: deURL))

        HomeRenderLocalization.useStrings(enBundle)
        let enPhoto = HomeAttachmentSummary.label(AttachmentPreview(kind: .photo, count: 1))
        #expect(enPhoto == "Photo")

        HomeRenderLocalization.useStrings(deBundle)
        let dePhoto = HomeAttachmentSummary.label(AttachmentPreview(kind: .photo, count: 1))
        #expect(dePhoto != enPhoto)
        #expect(!dePhoto.isEmpty)
        #else
        #expect(HomeRenderLocalization.bundle === HomeRenderLocalization.packageStrings)
        #endif
    }
}
