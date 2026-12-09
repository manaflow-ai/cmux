import AppKit
@testable import CmuxNextDesign
import CmuxNextTestSupport
import Foundation
import Testing

/// https://github.com/manaflow-ai/cmux/issues/44844: a change of `appearance.fontSmoothing` while
/// the app runs reached web pages at once but not the sidebar: its text (``ChromeLabel``,
/// ``ChromeTextLayer`` through ``GlyphMask``) read the smoothing AppKit latched at launch and kept
/// its glyph images. Chrome text now follows ``ProcessFontSmoothing/chrome``, which a live change
/// (``ProcessFontSmoothing/applyLive(_:)``) moves, and draws again when it does.
@MainActor @Suite(.serialized, .closesItsWindows) struct ChromeFontSmoothingLiveTests {
    private static let on = ProcessFontSmoothing(smoothsStems: true)
    private static let off = ProcessFontSmoothing(smoothsStems: false)
    /// Light ink on dark: the case stem darkening thickens most.
    private static let ink = NSColor(srgbRed: 0.85, green: 0.87, blue: 0.95, alpha: 1)
    private static let text = "Workspace notes 0123 quick brown fox"

    /// Core Graphics smooths when asked in this process: a process launched with smoothing off at the
    /// Core Graphics level (`-AppleFontSmoothing 0`) draws both alike (ProcessFontSmoothingTests).
    private static var coreGraphicsSmooths: Bool {
        let global = UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)?[ProcessFontSmoothing.defaultsKey]
        return (global as? NSNumber)?.intValue != 0
    }

    /// Runs `body` with `appearance.fontSmoothing` applied as `start` (``ProcessFontSmoothing/applyLive(_:)``
    /// writes this process's own `AppleFontSmoothing`), then puts this process's value back.
    private func withChrome(_ start: FontSmoothing, _ body: () throws -> Void) rethrows {
        let key = ProcessFontSmoothing.defaultsKey as CFString
        let saved = CFPreferencesCopyValue(key, kCFPreferencesCurrentApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        defer {
            if let saved { UserDefaults.standard.set(saved, forKey: ProcessFontSmoothing.defaultsKey) } else {
                UserDefaults.standard.removeObject(forKey: ProcessFontSmoothing.defaultsKey)
            }
        }
        ProcessFontSmoothing.applyLive(start)
        try body()
    }

    private func window(with view: NSView) -> NSWindow {
        _ = NSApplication.shared // ChromeTextRefresh walks NSApp's windows
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 80), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 80))
        root.wantsLayer = true
        root.addSubview(view)
        window.contentView = root
        // On screen, as the sidebar is: AppKit displays its layers and lists it in NSApp.windows.
        window.orderFrontRegardless()
        return window
    }

    /// Lays the window out and displays it, as a frame of the app does.
    private func show(_ window: NSWindow) {
        window.contentView?.layoutSubtreeIfNeeded()
        window.contentView?.displayIfNeeded()
        CATransaction.flush()
    }

    /// The alpha sum of a glyph mask image.
    private static func coverage(_ contents: Any?) -> Int {
        guard let contents else { return 0 }
        let object = contents as CFTypeRef
        guard CFGetTypeID(object) == CGImage.typeID else { return 0 }
        let image = unsafeDowncast(object, to: CGImage.self)
        guard let data = image.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else { return 0 }
        var sum = 0
        for row in 0..<image.height {
            for column in 0..<image.width { sum += Int(bytes[row * image.bytesPerRow + column * 4 + 3]) }
        }
        return sum
    }

    /// The glyph mask a ``ChromeLabel`` shows (its fill layer's mask).
    private static func labelMask(_ label: ChromeLabel) -> CALayer? {
        label.layer?.sublayers?.lazy.compactMap(\.mask).first
    }

    @Test func weightNamesTheSmoothing() {
        let ink = Self.ink.cgColor
        #expect(GlyphMask.weight(of: ink, smoothing: Self.on) != GlyphMask.weight(of: ink, smoothing: Self.off),
                "an image kept for one smoothing must never show for the other")
        #expect(GlyphMask.weight(of: ink, smoothing: Self.on) == GlyphMask.weight(of: ink, smoothing: Self.on))
    }

    @Test func chromeFollowsTheSettingWhileAppKitKeepsTheLaunchValue() {
        let launch = ProcessFontSmoothing.current
        withChrome(.subpixel) {
            #expect(ProcessFontSmoothing.chrome == Self.on)
            #expect(ProcessFontSmoothing.applyLive(.antialiased) == Self.off)
            #expect(ProcessFontSmoothing.chrome == Self.off)
            #expect(ProcessFontSmoothing.current == launch, "AppKit's launch value does not move")
        }
    }

    /// Displays `label`'s layer as the next frame would (`updateLayer`); a test runner with no
    /// window server frames does not display it on its own.
    private func display(_ label: ChromeLabel) {
        label.layer?.displayIfNeeded()
        CATransaction.flush()
    }

    /// A sidebar row's subtitle: the label draws again in the new smoothing, lighter when thin.
    @Test func chromeLabelDrawsAgainOnALiveChange() {
        withChrome(.subpixel) {
            let label = ChromeLabel(labelWithString: Self.text)
            label.wantsLayer = true
            label.font = .systemFont(ofSize: TypeScale.Base.body)
            label.textColor = Self.ink
            label.frame = NSRect(x: 8, y: 30, width: 380, height: 20)
            let window = window(with: label)
            defer { window.close() }
            show(window)
            display(label)
            let smoothed = Self.coverage(Self.labelMask(label)?.contents)
            let draws = label.glyphDraws
            #expect(smoothed > 0)

            ProcessFontSmoothing.applyLive(.antialiased)
            #expect(label.needsDisplay, "a smoothing change marks every chrome label on screen")
            show(window)
            display(label)
            let thin = Self.coverage(Self.labelMask(label)?.contents)
            #expect(label.glyphDraws == draws + 1, "the glyphs draw again in the new smoothing")
            #expect(thin > 0)
            if Self.coreGraphicsSmooths { #expect(Double(smoothed) > Double(thin) * 1.05, "smoothed \(smoothed), thin \(thin)") }

            // Back: the first smoothing's image is drawn again, the same as before.
            ProcessFontSmoothing.applyLive(.subpixel)
            show(window)
            display(label)
            #expect(Self.coverage(Self.labelMask(label)?.contents) == smoothed)
        }
    }

    /// A sidebar row's title (``MarqueeLabel``) and a tab's title: the text layer shows the new
    /// smoothing's glyphs.
    @Test func chromeTextLayerDrawsAgainOnALiveChange() throws {
        try withChrome(.subpixel) {
            let title = MarqueeLabel(gate: Motion.sidebar, frame: NSRect(x: 8, y: 30, width: 380, height: 20))
            title.font = .systemFont(ofSize: TypeScale.Base.body)
            title.textColor = Self.ink
            title.stringValue = Self.text
            let window = window(with: title)
            defer { window.close() }
            show(window)
            let text = try #require(title.layer?.sublayers?.first { $0 is ChromeTextLayer } as? ChromeTextLayer)
            let glyphs = try #require(text.sublayers?.lazy.compactMap(\.mask).first)
            text.frame = CGRect(x: 0, y: 0, width: 380, height: 20)
            glyphs.displayIfNeeded()
            let smoothed = Self.coverage(glyphs.contents)
            #expect(smoothed > 0)

            ProcessFontSmoothing.applyLive(.antialiased)
            glyphs.displayIfNeeded()
            let thin = Self.coverage(glyphs.contents)
            #expect(thin > 0)
            #expect(thin != smoothed || !Self.coreGraphicsSmooths, "the text layer still shows the launch smoothing's glyphs")
            if Self.coreGraphicsSmooths { #expect(Double(smoothed) > Double(thin) * 1.05, "smoothed \(smoothed), thin \(thin)") }
        }
    }

    /// Previewing `appearance.fontSmoothing` (from Settings or Cmd+Shift+P) updates `ProcessFontSmoothing.chrome`
    /// and redraws chrome labels and `FontSmoothingRefreshable` views live without mutating `UserDefaults`,
    /// and `endPreview()` restores the saved smoothing.
    @Test func previewLiveAndEndPreviewRefreshChromeWithoutWritingDefaults() {
        withChrome(.subpixel) {
            final class CustomTextView: NSView, FontSmoothingRefreshable {
                var refreshes = 0
                func fontSmoothingDidChange() {
                    refreshes += 1
                    needsDisplay = true
                }
            }
            let label = ChromeLabel(labelWithString: Self.text)
            label.wantsLayer = true
            label.font = .systemFont(ofSize: TypeScale.Base.body)
            label.textColor = Self.ink
            label.frame = NSRect(x: 8, y: 40, width: 380, height: 20)
            let custom = CustomTextView(frame: NSRect(x: 8, y: 10, width: 120, height: 20))
            // Intentionally non-layer-backed so ChromeTextRefresh must reach it via the NSView tree.
            custom.wantsLayer = false
            let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 80))
            container.addSubview(label)
            container.addSubview(custom)
            let window = window(with: container)
            defer {
                ProcessFontSmoothing.endPreview()
                window.close()
            }
            show(window)
            display(label)
            let savedBefore = UserDefaults.standard.integer(forKey: ProcessFontSmoothing.defaultsKey)

            ProcessFontSmoothing.previewLive(.antialiased)
            #expect(ProcessFontSmoothing.chrome == Self.off)
            #expect(UserDefaults.standard.integer(forKey: ProcessFontSmoothing.defaultsKey) == savedBefore,
                    "preview must not write UserDefaults")
            #expect(label.needsDisplay, "preview marks chrome labels for redraw")
            #expect(custom.refreshes == 1, "preview notifies FontSmoothingRefreshable views")
            #expect(custom.needsDisplay)

            show(window)
            display(label)

            ProcessFontSmoothing.endPreview()
            #expect(ProcessFontSmoothing.chrome == Self.on)
            #expect(label.needsDisplay, "endPreview restores and marks chrome labels for redraw")
            #expect(custom.refreshes == 2, "endPreview notifies FontSmoothingRefreshable views")
        }
    }

    /// Attributed strings with per-run colors (command palette search highlights, omnibar suggestions,
    /// sidebar status lines) redraw live when smoothing changes while preserving each run's color.
    @Test func chromeLabelWithPerRunColorsRedrawsOnLiveSmoothingChange() throws {
        try withChrome(.subpixel) {
            let text = NSMutableAttributedString(string: "Toggle ", attributes: [
                .font: NSFont.systemFont(ofSize: TypeScale.Base.body),
                .foregroundColor: NSColor(srgbRed: 0.95, green: 0.25, blue: 0.25, alpha: 1),
            ])
            text.append(NSAttributedString(string: "Smoothing", attributes: [
                .font: NSFont.systemFont(ofSize: TypeScale.Base.body),
                .foregroundColor: NSColor(srgbRed: 0.25, green: 0.55, blue: 0.98, alpha: 1),
            ]))
            let label = ChromeLabel(labelWithAttributedString: text)
            label.wantsLayer = true
            label.frame = NSRect(x: 8, y: 30, width: 380, height: 22)
            let window = window(with: label)
            defer {
                ProcessFontSmoothing.endPreview()
                window.close()
            }
            show(window)
            display(label)
            let glyphs = try #require(label.fill.sublayers?.first)
            let smoothed = Self.coverage(glyphs.contents)
            let draws = label.glyphDraws
            #expect(smoothed > 0)

            ProcessFontSmoothing.previewLive(.antialiased)
            #expect(label.needsDisplay)
            show(window)
            display(label)
            let thin = Self.coverage(glyphs.contents)
            #expect(label.glyphDraws == draws + 1)
            #expect(thin > 0)
            if Self.coreGraphicsSmooths { #expect(Double(smoothed) > Double(thin) * 1.05, "smoothed \(smoothed), thin \(thin)") }
        }
    }

    /// A chrome label or text layer detached from its window while smoothing changed (for example in
    /// another workspace or a closed popover) refreshes when it returns to a window or lays out again.
    @Test func detachedChromeLabelAndTextLayerRefreshWhenShownAgain() throws {
        try withChrome(.subpixel) {
            let label = ChromeLabel(labelWithString: Self.text)
            label.wantsLayer = true
            label.font = .systemFont(ofSize: TypeScale.Base.body)
            label.textColor = Self.ink
            label.frame = NSRect(x: 8, y: 30, width: 380, height: 20)
            let window = window(with: label)
            defer { window.close() }
            show(window)
            display(label)
            let drawsBefore = label.glyphDraws

            let host = try #require(label.superview)
            label.removeFromSuperview()
            ProcessFontSmoothing.applyLive(.antialiased)
            host.addSubview(label)
            #expect(label.needsDisplay, "returning to a window after a smoothing change marks the label for redraw")
            show(window)
            display(label)
            #expect(label.glyphDraws == drawsBefore + 1)
        }
    }
}
