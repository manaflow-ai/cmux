import AppKit
import CmuxNextActions
import CmuxNextDesign
@testable import CmuxNextPalette
import CmuxNextTestSupport
import Foundation
import Testing

/// Command Palette labels (``PaletteLabel``) and custom-drawn shortcut keycaps (``PaletteKeycapsView``)
/// follow live `appearance.fontSmoothing` previews and changes alongside web views.
@MainActor
@Suite(.serialized, .paletteRanker, .closesItsWindows)
struct PaletteFontSmoothingLiveTests {
    private func withChrome(_ start: FontSmoothing, _ body: () throws -> Void) rethrows {
        let key = ProcessFontSmoothing.defaultsKey as CFString
        let saved = CFPreferencesCopyValue(key, kCFPreferencesCurrentApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        defer {
            ProcessFontSmoothing.endPreview()
            if let saved {
                UserDefaults.standard.set(saved, forKey: ProcessFontSmoothing.defaultsKey)
            } else {
                UserDefaults.standard.removeObject(forKey: ProcessFontSmoothing.defaultsKey)
            }
        }
        ProcessFontSmoothing.applyLive(start)
        try body()
    }

    @Test func paletteLabelsAndKeycapsRedrawOnLiveFontSmoothingPreview() async throws {
        _ = NSApplication.shared
        let commands = PaletteController(registry: ActionRegistry.standard(), sources: PaletteSources(), frecencyPersistence: nil)
        commands.show(.commands)
        await commands.model.settle()
        defer { commands.closeForTest() }

        try withChrome(.subpixel) {
            let content = PaletteContentView(model: commands.model)
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: PaletteLayout.windowSize),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = content
            window.orderFrontRegardless()
            defer { window.closeAfterTest() }
            content.layoutSubtreeIfNeeded()
            content.displayIfNeeded()
            CATransaction.flush()

            let allViews = Self.descendants(of: content)
            let labels = allViews.compactMap { $0 as? PaletteLabel }.filter { !$0.isHiddenOrHasHiddenAncestor }
            let keycaps = allViews.compactMap { $0 as? PaletteKeycapsView }.filter { !$0.isHiddenOrHasHiddenAncestor }
            #expect(!labels.isEmpty, "palette renders visible PaletteLabel views")
            #expect(!keycaps.isEmpty, "palette renders visible PaletteKeycapsView views")

            for label in labels { label.needsDisplay = false }
            for keycap in keycaps { keycap.needsDisplay = false }

            ProcessFontSmoothing.previewLive(.antialiased)
            #expect(labels.allSatisfy { $0.needsDisplay }, "preview marks every visible PaletteLabel for redraw")
            #expect(keycaps.allSatisfy { $0.needsDisplay }, "preview marks every visible PaletteKeycapsView for redraw")

            for label in labels { label.needsDisplay = false }
            for keycap in keycaps { keycap.needsDisplay = false }

            ProcessFontSmoothing.endPreview()
            #expect(labels.allSatisfy { $0.needsDisplay }, "endPreview marks every visible PaletteLabel for redraw")
            #expect(keycaps.allSatisfy { $0.needsDisplay }, "endPreview marks every visible PaletteKeycapsView for redraw")
        }
    }

    private static func descendants(of view: NSView) -> [NSView] {
        view.subviews + view.subviews.flatMap(descendants(of:))
    }
}
