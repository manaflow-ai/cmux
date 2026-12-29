import AppKit
import CmuxNextTestSupport
import CmuxTheme
@testable import CmuxNextDesign
import Testing

@MainActor
@Suite(.serialized, .closesItsWindows) struct ThemedTextFieldCacheTests {
    @Test func textFieldAndSecureFieldSkipRedundantThemeColorPasses() {
        _ = NSApplication.shared
        let field = ThemedTextField(frame: .zero)
        var applies = 0
        field.onApplyThemeColors = { applies += 1 }

        field.placeholderString = "Search"
        #expect(applies == 1)

        // Repeat placeholder, appearance, and window notifications with identical resolved colors skip work.
        field.placeholderString = "Search"
        field.viewDidChangeEffectiveAppearance()
        field.applyThemeColors()
        #expect(applies == 1)

        // Updating placeholder invalidates once.
        field.placeholderString = "Filter"
        #expect(applies == 2)

        let secure = ThemedSecureTextField(frame: .zero)
        var secureApplies = 0
        secure.onApplyThemeColors = { secureApplies += 1 }
        secure.placeholderString = "Token"
        #expect(secureApplies == 1)
        secure.placeholderString = "Token"
        secure.applyThemeColors()
        #expect(secureApplies == 1)
    }

    @Test func refocusingRestoresMutatedSharedFieldEditorColors() throws {
        _ = NSApplication.shared
        let scope = ThemeScope(level: .room)
        let input = ThemeInput(background: ThemeRGB(hex: 0x2B1650), foreground: ThemeRGB(hex: 0xF4E3FF))
        scope.setOverride(try #require(ThemeSpec("Field Editor Cache Purple")), input: input, animated: false)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 120),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let root = try #require(window.contentView)
        scope.root(root)

        let field = ThemedTextField(frame: NSRect(x: 16, y: 60, width: 240, height: 24))
        field.stringValue = "hello"
        let secure = ThemedSecureTextField(frame: NSRect(x: 16, y: 20, width: 240, height: 24))
        secure.stringValue = "secret"
        root.addSubview(field)
        root.addSubview(secure)

        let expectedInk = scope.perform { Palette.textPrimary }
        let expectedCaret = scope.perform { Palette.caret }
        let expectedSelection = scope.perform { Palette.textSelection }

        // Focus -> end editing -> mutate shared editor -> re-focus must restore themed editor colors.
        for inputField in [field as NSTextField, secure as NSTextField] {
            #expect(window.makeFirstResponder(inputField))
            let editor = try #require(inputField.currentEditor() as? NSTextView)

            #expect(window.makeFirstResponder(nil))
            #expect(inputField.currentEditor() == nil)

            editor.textColor = .systemRed
            editor.insertionPointColor = .systemGreen
            editor.selectedTextAttributes = [.backgroundColor: NSColor.systemYellow]

            #expect(window.makeFirstResponder(inputField))
            let refocused = try #require(inputField.currentEditor() as? NSTextView)
            #expect(refocused === editor)

            let editorText = try #require(refocused.textColor)
            let editorSelection = try #require(refocused.selectedTextAttributes[.backgroundColor] as? NSColor)
            #expect(Self.distance(editorText, expectedInk, in: inputField.effectiveAppearance) < 0.03)
            #expect(Self.distance(refocused.insertionPointColor, expectedCaret, in: inputField.effectiveAppearance) < 0.03)
            #expect(Self.distance(editorSelection, expectedSelection, in: inputField.effectiveAppearance) < 0.03)
            #expect(window.makeFirstResponder(nil))
        }
        withExtendedLifetime(scope) {}
    }

    private static func distance(_ lhs: NSColor, _ rhs: NSColor, in appearance: NSAppearance) -> CGFloat {
        var resolvedL: NSColor?
        var resolvedR: NSColor?
        appearance.performAsCurrentDrawingAppearance {
            resolvedL = lhs.usingColorSpace(.extendedSRGB)
            resolvedR = rhs.usingColorSpace(.extendedSRGB)
        }
        guard let l = resolvedL, let r = resolvedR else { return .infinity }
        return max(
            abs(l.redComponent - r.redComponent),
            abs(l.greenComponent - r.greenComponent),
            abs(l.blueComponent - r.blueComponent)
        )
    }
}
