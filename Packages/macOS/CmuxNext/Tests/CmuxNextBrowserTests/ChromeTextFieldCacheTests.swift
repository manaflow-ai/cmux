import AppKit
@testable import CmuxNextBrowser
@testable import CmuxNextDesign
import Testing

@Suite("ChromeTextField cache")
@MainActor
struct ChromeTextFieldCacheTests {
    @Test func skipsDuplicateInkApplyAndRefreshesOnThemeSwitch() {
        let light = ThemeInput(
            background: ThemeRGB(hex: 0xF7F7F7),
            foreground: ThemeRGB(hex: 0x111111)
        )
        let dark = ThemeInput(
            background: ThemeRGB(hex: 0x141418),
            foreground: ThemeRGB(hex: 0xF2F2F4)
        )
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 40))
        let scope = ThemeScope(level: .room)
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(host)

        let field = ChromeTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        host.addSubview(field)
        field.setPlaceholder("Search or enter URL")
        field.reapplyColors()
        let firstText = field.textColorApplyCount
        let firstPlaceholder = field.placeholderApplyCount

        field.reapplyColors()
        field.viewDidChangeEffectiveAppearance()
        field.viewDidMoveToWindow()
        #expect(field.textColorApplyCount == firstText)
        #expect(field.placeholderApplyCount == firstPlaceholder)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        field.viewDidChangeEffectiveAppearance()
        #expect(field.textColorApplyCount == firstText + 1)
        #expect(field.placeholderApplyCount == firstPlaceholder + 1)

        field.reapplyColors()
        #expect(field.textColorApplyCount == firstText + 1)
        #expect(field.placeholderApplyCount == firstPlaceholder + 1)
    }

    @Test func restoresSharedFieldEditorColorsWhenMutatedBetweenFocuses() throws {
        let dark = ThemeInput(
            background: ThemeRGB(hex: 0x141418),
            foreground: ThemeRGB(hex: 0xF2F2F4)
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 120),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let root = try #require(window.contentView)
        let scope = ThemeScope(level: .room)
        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        scope.root(root)

        let field = ChromeTextField(frame: NSRect(x: 16, y: 40, width: 220, height: 24))
        field.stringValue = "https://cmux.dev"
        root.addSubview(field)

        let expectedCaret = scope.perform { Palette.caret }
        let expectedSelection = scope.perform { Palette.textSelection }

        #expect(window.makeFirstResponder(field))
        let editor = try #require(field.currentEditor() as? NSTextView)
        let firstApplies = field.editorColorsApplyCount
        #expect(firstApplies >= 1)

        // Repeated reapply while the shared editor is already aligned skips redundant writes.
        field.reapplyColors()
        #expect(field.editorColorsApplyCount == firstApplies)

        // End editing and simulate another field mutating the shared window field editor.
        #expect(window.makeFirstResponder(nil))
        #expect(field.currentEditor() == nil)
        editor.insertionPointColor = .systemGreen
        editor.selectedTextAttributes = [.backgroundColor: NSColor.systemYellow]

        // Refocusing the field with the same editor instance must restore its themed ink.
        #expect(window.makeFirstResponder(field))
        let refocused = try #require(field.currentEditor() as? NSTextView)
        #expect(refocused === editor)
        #expect(field.editorColorsApplyCount == firstApplies + 1)

        let refocusedSelection = try #require(refocused.selectedTextAttributes[.backgroundColor] as? NSColor)
        #expect(refocused.selectedTextAttributes.count == 1)
        #expect(refocused.insertionPointColor.usingColorSpace(.sRGB) == expectedCaret.usingColorSpace(.sRGB))
        #expect(refocusedSelection.usingColorSpace(.sRGB) == expectedSelection.usingColorSpace(.sRGB))

        // Once restored, another reapply is skipped again.
        field.reapplyColors()
        #expect(field.editorColorsApplyCount == firstApplies + 1)

        #expect(window.makeFirstResponder(nil))
        withExtendedLifetime(scope) {}
    }
}
