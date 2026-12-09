import AppKit
@testable import CmuxNextDesign
import Testing

/// u2647: the settings approval sheet ("Change browser.searchEngine?") showed Cancel and
/// Change with no sign that Escape and Return press them. Every cmux dialog button now
/// shows the key that presses it, and that key really presses it.
@MainActor @Suite struct DialogKeyHintTests {
    /// The approval sheet's spec (`DestructiveConfirmation.spec`): Cancel, then the default.
    nonisolated static let approval = CmuxDialogSpec(title: "Change browser.searchEngine?", lines: ["Set it to duckduckgo."],
                                         buttons: [.cancel(), CmuxDialogButton(id: "confirm", title: "Change", role: .default)])
    /// The quit sheet's shape: Don't Save with Command-D, Cancel, Save.
    nonisolated static let unsaved = CmuxDialogSpec(title: "Save changes?", buttons: [
        CmuxDialogButton(id: "discard", title: "Don't Save", role: .destructive, key: "d"),
        .cancel(),
        CmuxDialogButton(id: "save", title: "Save", role: .default),
    ])
    /// One plain button: Escape presses it (the spec's cancel button).
    nonisolated static let notice = CmuxDialogSpec(title: "Done", buttons: [CmuxDialogButton(id: "close", title: "Close")])
    /// One default button: Return and Escape both press it; Return is the one shown.
    nonisolated static let ok = CmuxDialogSpec(title: "Saved", buttons: [.ok()])

    @Test func theApprovalSheetShowsEscapeOnCancelAndReturnOnChange() {
        let spec = Self.approval
        #expect(CmuxDialogKeys.hint(for: spec.buttons[0], in: spec) == .escape)
        #expect(CmuxDialogKeys.hint(for: spec.buttons[1], in: spec) == .return)
        #expect(CmuxDialogKeyHint.escape.glyph == "esc")
        #expect(CmuxDialogKeyHint.return.glyph == "return")
    }

    @Test func aCommandKeyButtonShowsItsChord() {
        let spec = Self.unsaved
        #expect(CmuxDialogKeys.hint(for: spec.buttons[0], in: spec) == .command("d"))
        #expect(CmuxDialogKeyHint.command("d").glyph == "⌘D")
        #expect(CmuxDialogKeys.hint(for: spec.buttons[1], in: spec) == .escape)
        #expect(CmuxDialogKeys.hint(for: spec.buttons[2], in: spec) == .return)
    }

    @Test func aLoneButtonShowsTheKeyThatPressesIt() {
        #expect(CmuxDialogKeys.hint(for: Self.notice.buttons[0], in: Self.notice) == .escape)
        #expect(CmuxDialogKeys.hint(for: Self.ok.buttons[0], in: Self.ok) == .return)
    }

    /// No button shows a key that does not press it, and every button a key presses shows one.
    @Test(arguments: [approval, unsaved, notice, ok])
    func everyShownKeyPressesItsButton(_ spec: CmuxDialogSpec) throws {
        for button in spec.buttons {
            let hint = try #require(CmuxDialogKeys.hint(for: button, in: spec), "\(button.title) shows no key")
            #expect(CmuxDialogKeys.action(for: hint.key, modifiers: hint.modifiers, in: spec) == .press(button.id),
                    "\(button.title) shows \(hint.glyph), which does not press it")
        }
    }

    /// The shown dialog: each button gets its keycap (the overlay page draws it), and pressing
    /// the shown key answers that button. A button view drawing that keycap (native cards) carries it
    /// in its title, and VoiceOver reads the key.
    @Test(arguments: [approval, unsaved])
    func theShownDialogShowsAndAnswersEachKey(_ spec: CmuxDialogSpec) throws {
        for button in spec.buttons {
            let dialog = CmuxDialogPresentation(id: 1, spec: spec, activeLook: nil)
            let hint = try #require(dialog.hint(for: button), "\(button.title) shows no key")
            let buttonView = CmuxDialogButtonView(button, hint: hint, target: nil, action: NSSelectorFromString("noop:"))
            #expect(buttonView.attributedTitle.string.contains(hint.glyph))
            #expect(buttonView.attributedTitle.string.hasPrefix(button.title))
            #expect(buttonView.accessibilityLabel() == button.title, "automation finds buttons by title")
            #expect(buttonView.accessibilityHelp()?.contains(hint.spokenName) == true)
            var pressed: String?
            dialog.onPress = { pressed = $0 }
            #expect(dialog.handle(hint.key, modifiers: hint.modifiers))
            #expect(pressed == button.id)
        }
    }

    /// A retitled button ("Copy Link" turning into "Copied") keeps its keycap.
    @Test func aRetitledButtonKeepsItsKey() throws {
        let view = CmuxDialogButtonView(CmuxDialogButton(id: "copy", title: "Copy Link", role: .default), hint: .return,
                                        target: nil, action: NSSelectorFromString("noop:"))
        view.retitle("Copied")
        #expect(view.attributedTitle.string.hasPrefix("Copied"))
        #expect(view.attributedTitle.string.contains("return"))
    }

    @Test func theSpokenKeysAreWords() {
        #expect(CmuxDialogKeyHint.return.spokenName == "Return")
        #expect(CmuxDialogKeyHint.escape.spokenName == "Escape")
        #expect(CmuxDialogKeyHint.command("d").spokenName == "Command-D")
    }

    /// Destructive confirmations without a separate `.default` button confirm on Return and show the Return hint.
    @Test func destructiveDialogConfirmsOnReturnAndShowsHint() {
        let spec = CmuxDialogSpec(title: "Delete worktree?", buttons: [
            .cancel(),
            CmuxDialogButton(id: "delete", title: "Delete", role: .destructive),
        ])
        let dialog = CmuxDialogPresentation(id: 2, spec: spec, activeLook: nil)
        #expect(dialog.hint(for: spec.buttons[1]) == .return)
        var pressed: [String] = []
        dialog.onPress = { pressed.append($0) }
        #expect(dialog.handle(.return, modifiers: []))
        #expect(pressed == ["delete"])
    }

    /// Person-only consent dialogs show the Return hint, ignore synthetic Return, and confirm on verified hardware Return.
    @Test func personOnlyDialogConfirmsOnVerifiedHardwareReturnOnly() throws {
        let spec = CmuxDialogSpec(title: "Allow access?", buttons: [
            .cancel(),
            CmuxDialogButton(id: "allow", title: "Allow", role: .default, personOnly: true),
        ])
        let dialog = CmuxDialogPresentation(id: 3, spec: spec, activeLook: nil)
        #expect(dialog.hint(for: spec.buttons[1]) == .return)
        var pressed: [String] = []
        dialog.onPress = { pressed.append($0) }
        #expect(!dialog.handle(.return, modifiers: []))
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                                  timestamp: ProcessInfo.processInfo.systemUptime + 10,
                                                  windowNumber: 0, context: nil, characters: "\r",
                                                  charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        dialog.isPersonEvent = { _ in false }
        #expect(!dialog.handle(event))
        #expect(pressed.isEmpty)
        dialog.isPersonEvent = { _ in true }
        #expect(dialog.handle(event))
        #expect(pressed == ["allow"])
    }

    /// Leo 2026-11-22: "this command palette's icons are really bad and not even properly depicting the keys".
    /// A keycap prints a named key as the Mac keyboard does, keeps modifiers and other keys as they are, and a
    /// chord splits into its strokes.
    @Test func keycapsPrintTheKeysAsTheKeyboardDoes() {
        #expect(["↩", "⏎", "↵", "\r"].map(\.keycapLegend) == ["return", "return", "return", "return"])
        #expect("⇥".keycapLegend == "tab")
        #expect("⎋".keycapLegend == "esc")
        #expect("Esc".keycapLegend == "esc")
        #expect("⌫".keycapLegend == "delete")
        #expect(["⌘", "⌥", "⌃", "⇧", "J", ",", "1…9"].map(\.keycapLegend) == ["⌘", "⌥", "⌃", "⇧", "J", ",", "1…9"])
        #expect("⌘↩".keycapText == "⌘ return")
        #expect("⇧⇥".keycapText == "⇧ tab")
        #expect("⇧⌘P".keycapText == "⇧⌘P")
        #expect(["⌘", "J", "S"].keycapStrokes == [["⌘", "J"], ["S"]])
        #expect(["⇧", "⌘", "P"].keycapStrokes == [["⇧", "⌘", "P"]])
        #expect(["⌃", "B", "⌥", "1…9"].keycapStrokes == [["⌃", "B"], ["⌥", "1…9"]])
    }
}
