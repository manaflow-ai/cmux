import CmuxNextDesign
@testable import CmuxNextSettings
import Foundation
import Testing

/// Window Opacity and Picture Opacity are two settings (Lawrence, 2026-12-06: "we need separate
/// settings for window transparency vs background image/video transparency"). Until then
/// `appearance.backgroundOpacity` was the window's opacity without a picture and the tint over one,
/// so one slider moved both (5440fb91, 2026-10-20). These read and write the new keys through the
/// real settings file and move an old file's picture tint to Picture Opacity once.
@MainActor @Suite(.serialized) struct WindowPictureOpacitySettingTests {
    static func parse(_ appearance: [String: JSONValue]) -> CmuxConfigSnapshot {
        CmuxConfigSnapshot.parse(.object(["appearance": .object(appearance)]), validDensities: [], validMetrics: [])
    }

    @Test func eachNewKeyReadsItsOwnValueAndADefaultWhenUnset() {
        let unset = Self.parse([:])
        #expect(WindowBackgroundSetting.pictureOpacity(in: unset.root) == nil)
        #expect(unset.windowBackground.blurRadius == nil)
        #expect(WindowBackgroundSetting.videoPlayback(in: unset.root) == .visible)
        #expect(unset.diagnostics.isEmpty, "\(unset.diagnostics)")

        let set = Self.parse(["backgroundOpacity": 0.9, "pictureOpacity": 0.35, "backgroundBlurRadius": 30,
                              "backgroundVideoPlayback": "focused"])
        #expect(set.windowBackground.opacity == 0.9)
        #expect(WindowBackgroundSetting.pictureOpacity(in: set.root) == 0.35)
        #expect(set.windowBackground.blurRadius == 30)
        #expect(WindowBackgroundSetting.videoPlayback(in: set.root) == .focused)
        #expect(set.diagnostics.isEmpty, "\(set.diagnostics)")
    }

    @Test func aBadValueReadsAsUnsetAndSaysWhere() {
        let snapshot = Self.parse(["pictureOpacity": 1.5, "backgroundBlurRadius": "big", "backgroundVideoPlayback": "always"])
        #expect(WindowBackgroundSetting.pictureOpacity(in: snapshot.root) == nil)
        #expect(snapshot.windowBackground.blurRadius == nil)
        #expect(WindowBackgroundSetting.videoPlayback(in: snapshot.root) == .visible)
        let paths = Set(snapshot.diagnostics.map(\.path))
        #expect(paths.isSuperset(of: ["appearance.pictureOpacity", "appearance.backgroundBlurRadius",
                                      "appearance.backgroundVideoPlayback"]), "\(snapshot.diagnostics)")
    }

    @Test func theRowsAreOnTheSchemaAndTakeTheirRanges() throws {
        let picture = try #require(SettingsSchema.descriptor(for: WindowBackgroundSetting.pictureOpacityPath))
        #expect(picture.accepts(0.4) && !picture.accepts(1.2))
        let radius = try #require(SettingsSchema.descriptor(for: WindowBackgroundSetting.blurRadiusPath))
        #expect(radius.accepts(20) && !radius.accepts(-1))
        let video = try #require(SettingsSchema.descriptor(for: WindowBackgroundSetting.backgroundVideoPlaybackPath))
        #expect(video.accepts("paused") && !video.accepts("sometimes"))
        let window = try #require(SettingsSchema.descriptor(for: WindowBackgroundSetting.opacityPath))
        #expect(window.title == "Window Opacity")
    }

    @Test func settingsWritePictureOpacityApartAndARelaunchReadsBoth() async throws {
        let home = try ThemeFileTests.Home()
        defer { withExtendedLifetime(home) {} }
        let settings = try ThemeFileTests.controller(home, config: #"{ "appearance": { "background": "desktop" } }"#)
        await settings.reload()
        let picture = try #require(SettingsSchema.descriptor(for: WindowBackgroundSetting.pictureOpacityPath))
        let window = try #require(SettingsSchema.descriptor(for: WindowBackgroundSetting.opacityPath))
        try await settings.setSetting(picture, to: 0.45, by: .user)
        try await settings.setSetting(window, to: 0.7, by: .user)
        #expect(settings.fileRoot.value(at: WindowBackgroundSetting.pictureOpacityPath) == 0.45)
        #expect(settings.fileRoot.value(at: WindowBackgroundSetting.opacityPath) == 0.7)

        let relaunched = try ThemeFileTests.controller(home, config: String(decoding: Data(contentsOf: home.config), as: UTF8.self))
        await relaunched.reload()
        #expect(WindowBackgroundSetting.pictureOpacity(in: relaunched.snapshot.root) == 0.45)
        #expect(relaunched.snapshot.windowBackground.opacity == 0.7)
    }

    // MARK: - Migration

    @Test func anOldPictureTintBecomesPictureOpacityAndTheWindowStaysCovered() {
        let edits = SettingsController.pictureOpacityEdits(in: ["appearance": ["background": "monet", "backgroundOpacity": 0.7]])
        #expect(edits.count == 2)
        #expect(edits.first { $0.path == WindowBackgroundSetting.pictureOpacityPath }?.value == 0.3)
        #expect(edits.contains { $0.path == WindowBackgroundSetting.opacityPath && $0.value == Optional<JSONValue>.none })
        #expect(SettingsController.pictureOpacityEdits(in: ["appearance": ["backdropArt": "monet", "backgroundOpacity": 0.7]]).count == 2,
                "the older art is the app's own picture too")
        // Only a light or dark side or a display shows a picture: the value moves to Picture Opacity
        // there and stays the window's opacity where no picture shows.
        for appearance: JSONValue in [["backgroundDark": "monet", "backgroundOpacity": 0.6],
                                      ["displayBackgrounds": ["1": "daily"], "backgroundOpacity": 0.6]] {
            let edits = SettingsController.pictureOpacityEdits(in: ["appearance": appearance])
            #expect(edits.count == 1 && edits.first?.path == WindowBackgroundSetting.pictureOpacityPath, "\(edits)")
            #expect(edits.first?.value == 0.4)
        }
    }

    @Test func aWindowWithoutAPictureOrWithPictureOpacityKeepsItsKeys() {
        #expect(SettingsController.pictureOpacityEdits(in: ["appearance": ["backgroundOpacity": 0.7]]).isEmpty)
        #expect(SettingsController.pictureOpacityEdits(in: ["appearance": ["background": "none", "backgroundOpacity": 0.7]]).isEmpty)
        #expect(SettingsController.pictureOpacityEdits(in: ["appearance": ["background": "monet", "backgroundOpacity": 0.7,
                                                                  "pictureOpacity": 0.5]]).isEmpty)
        #expect(SettingsController.pictureOpacityEdits(in: ["appearance": ["background": "monet"]]).isEmpty)
    }

    @Test func theLaunchMigratesTheFileOnceAndANewWindowOpacityStays() async throws {
        let home = try ThemeFileTests.Home()
        defer { withExtendedLifetime(home) {} }
        let config = #"{ "appearance": { "background": "monet", "backgroundOpacity": 0.6, "backgroundBlur": "glass" } }"#
        let settings = try ThemeFileTests.controller(home, config: config)
        await settings.reload()
        #expect(try await settings.migratePictureOpacity())
        #expect(await settings.file.hasRecordBeside(suffix: SettingsController.pictureOpacityRecordSuffix), "another build would run it again")
        let root = try await settings.file.document()
        #expect(root.value(at: WindowBackgroundSetting.pictureOpacityPath) == 0.4)
        #expect(root.value(at: WindowBackgroundSetting.opacityPath) == nil)
        #expect(root.value(at: WindowBackgroundSetting.materialPath) == "glass", "the material is not the migration's")

        // The person now sets a Window Opacity over the picture: the next launch, of this build or
        // any other reading the file (its own defaults), keeps it.
        try await settings.file.set(0.8, at: WindowBackgroundSetting.opacityPath)
        try await settings.file.remove(WindowBackgroundSetting.pictureOpacityPath)
        #expect(try await !settings.migratePictureOpacity())
        #expect(try await settings.file.value(at: WindowBackgroundSetting.opacityPath) == 0.8)
    }
}
