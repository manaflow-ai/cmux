import AppKit
import CmuxNextDesign
@testable import CmuxNextHomeEngine
import Testing

/// Leo's screenshot of the Chief Settings card (2026-10-20): a Chief whose face is an emoji showed
/// it small on a large grey disc, beside the header's full-size face. An emoji fills the card's
/// disc with nothing behind it; letters draw the header's monogram.
@MainActor @Suite struct HomeChiefSettingsAvatarFaceTests {
    static func view() -> HomeChiefSettingsView {
        HomeChiefSettingsView(muxHome: FileManager.default.temporaryDirectory, source: AvatarOfflineChief())
    }

    @Test func anEmojiFaceFillsTheDisc() throws {
        let view = Self.view()
        view.setAvatar(picture: nil, text: "\u{1FAE1}")
        let button = view.avatarButton
        let font = try #require(button.font)
        #expect(button.showsEmoji)
        #expect(font.pointSize >= HomeChiefSettingsView.avatarSize * 0.7, "the emoji is \(font.pointSize) pt on a \(HomeChiefSettingsView.avatarSize) pt disc")
        #expect(button.layer?.backgroundColor == nil, "a grey disc behind the emoji")
    }

    /// Lucas 2026-12-08: the card's BU was a flat disc beside the header's grey gradient BU.
    @Test func lettersDrawTheHeadersMonogram() throws {
        let view = Self.view()
        view.setAvatar(picture: nil, text: "LL")
        let button = view.avatarButton
        #expect(!button.showsEmoji)
        #expect(button.monogram == "LL")
        #expect(button.image != nil, "the header's monogram image")
        #expect(button.title.isEmpty)
        #expect(button.layer?.backgroundColor == nil, "a theme disc behind the monogram's own disc")
    }

    @Test func aPictureHasNoDiscAndNoText() {
        let view = Self.view()
        view.setAvatar(picture: NSImage(size: NSSize(width: 8, height: 8)), text: "\u{1FAE1}")
        #expect(!view.avatarButton.showsEmoji)
        #expect(view.avatarButton.title.isEmpty)
        #expect(view.avatarButton.layer?.backgroundColor == nil)
    }

    @Test func rapidAvatarChoicesSaveInSelectionOrder() async throws {
        let home = try ChiefAvatarRegistryTests.folder()
        let cache = try ChiefAvatarRegistryTests.folder()
        let registry = ChiefAvatarRegistryTests.FakeRegistry(setDelay: .milliseconds(100))
        let avatars = HomeChiefAvatars(muxHome: home, registry: registry, cache: cache)
        let chief = HomeChiefAvatars.defaultChief
        let view = HomeChiefSettingsView(muxHome: home, source: AvatarOfflineChief())
        view.pictureStore = (avatars, chief)
        let picture = ChiefAvatarPicture(mediaType: "image/png", data: try ChiefAvatarRegistryTests.png())

        let first = view.usePicture(picture)
        view.usePicture(nil)
        await view.useAvatarPreset(.fox).value
        await first.value

        #expect(await registry.sets == 1)
        #expect(await avatars.read(chief: chief) == .text(HomeChiefAvatarPreset.fox.face))
    }
}

private struct AvatarOfflineChief: HomeChiefEngineSource {
    var isLocal: Bool { true }
    var place: String? { nil }
    func read() async throws(HomeChiefEngineError) -> HomeChiefSnapshot { throw .localUnreachable }
    func set(_ fields: [String: String?]) async throws(HomeChiefEngineError) -> HomeChiefSnapshot { throw .localUnreachable }
}
