import AppKit
import CmuxNextDesign
@testable import CmuxNextHomeEngine
import Testing

@MainActor @Suite struct HomeChiefNameAndAvatarFastPathTests {
    @Test func nameControlCachesEditorAndPillLayerStates() throws {
        final class Target: NSObject { @objc func act() {} }
        let target = Target()
        let field = ThemedTextField(string: "")
        let control = HomeChiefNameControl(field: field, target: target, action: #selector(Target.act))

        let editorState = try #require(control.appliedEditorLayerState)
        control.viewDidChangeEffectiveAppearance()
        #expect(control.appliedEditorLayerState == editorState)

        let pillState = try #require(control.displayButton.appliedLayerState)
        control.displayButton.applyTheme()
        #expect(control.displayButton.appliedLayerState == pillState)

        control.setTitle("Chief")
        control.setTitle("Chief")
        #expect(control.displayButton.accessibilityLabel()?.contains("Chief") == true)
    }

    @Test func avatarButtonCachesShowKeyAndLayerState() throws {
        let avatar = HomeChiefAvatarButton(size: 60)
        avatar.show(picture: nil, text: "CH")
        let key1 = try #require(avatar.appliedShowKey)
        let firstImage = avatar.image
        let layer1 = try #require(avatar.appliedLayerState)

        // Repeat show with identical monogram keeps rendered NSImage and LayerState.
        avatar.show(picture: nil, text: "CH")
        #expect(avatar.appliedShowKey == key1)
        #expect(avatar.image === firstImage)
        #expect(avatar.appliedLayerState == layer1)

        // Changing text updates ShowKey and image.
        avatar.show(picture: nil, text: "AI")
        #expect(avatar.appliedShowKey != key1)
    }
}
