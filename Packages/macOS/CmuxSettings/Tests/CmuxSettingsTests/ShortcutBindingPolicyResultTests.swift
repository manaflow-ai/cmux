import Testing
@testable import CmuxSettings

@Suite struct ShortcutBindingPolicyResultTests {
    @Test func showHideRequiresCommandOptionOrControl() {
        let shiftOnly = StoredShortcut(
            first: ShortcutStroke(
                key: "j",
                command: false,
                shift: true,
                option: false,
                control: false
            )
        )

        #expect(
            ShortcutAction.showHideAllWindows.shortcutBindingPolicyResult(
                for: shiftOnly
            ) != .accepted
        )
        #expect(
            ShortcutAction.showHideAllWindows.effectivePersistedShortcut(
                shiftOnly
            ) == nil
        )
    }

    @Test func showHideAcceptsShiftSpace() {
        let shiftSpace = StoredShortcut(first: ShortcutStroke(key: "space", shift: true))

        #expect(
            ShortcutAction.showHideAllWindows.shortcutBindingPolicyResult(
                for: shiftSpace
            ) == .accepted
        )
        #expect(
            ShortcutAction.showHideAllWindows.effectivePersistedShortcut(
                shiftSpace
            ) == shiftSpace
        )
    }

    @Test(arguments: ["j", "1", "/", "`", "\t", "\r", "←", "f5"])
    func showHideRejectsShiftOnlyOnOtherKeys(key: String) {
        let shiftOnly = StoredShortcut(first: ShortcutStroke(key: key, shift: true))

        #expect(
            ShortcutAction.showHideAllWindows.shortcutBindingPolicyResult(
                for: shiftOnly
            ) == .primaryModifierRequired
        )
    }

    @Test func showHideShiftOnlyFollowsRecordedSpaceKeyCode() {
        let recordedShiftSpace = StoredShortcut(
            first: ShortcutStroke(key: "space", shift: true, keyCode: 49)
        )
        let spaceNamedShiftJ = StoredShortcut(
            first: ShortcutStroke(key: "space", shift: true, keyCode: 38)
        )

        #expect(
            ShortcutAction.showHideAllWindows.shortcutBindingPolicyResult(
                for: recordedShiftSpace
            ) == .accepted
        )
        #expect(
            ShortcutAction.showHideAllWindows.shortcutBindingPolicyResult(
                for: spaceNamedShiftJ
            ) == .primaryModifierRequired
        )
    }

    @Test func showHideStillRejectsBareSpace() {
        #expect(
            ShortcutAction.showHideAllWindows.shortcutBindingPolicyResult(
                for: StoredShortcut(first: ShortcutStroke(key: "space"))
            ) == .primaryModifierRequired
        )
    }
}
