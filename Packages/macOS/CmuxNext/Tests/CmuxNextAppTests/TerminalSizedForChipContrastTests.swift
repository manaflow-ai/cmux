import AppKit
import CmuxTheme
@testable import CmuxNextDesign
@testable import CmuxNextTerminal
import CmuxNextTestSupport
import Foundation
import Testing

/// The dimensions chip takes the terminal's theme, not the window's appearance: its old Take over
/// button drew its title for the window's (with the app in light appearance and a dark terminal theme
/// the title was dark on the dark chip, Nov 8 capture). The chip's numbers and glyph draw in the
/// theme's inks, so they read on its fill in either mix.
@MainActor @Suite(.serialized, .closesItsWindows) struct TerminalSizedForChipContrastTests {
    private struct Mounted {
        let window: NSWindow
        let scope: ThemeScope
        let chip: TerminalSizedForChip
    }

    private static func mount(themeBackground: UInt32, foreground: UInt32, window appearance: NSAppearance.Name) throws -> Mounted {
        _ = NSApplication.shared
        let input = ThemeInput(background: ThemeRGB(hex: themeBackground), foreground: ThemeRGB(hex: foreground))
        let scope = ThemeScope(level: .room)
        scope.setOverride(try #require(ThemeSpec("Sized For Chip")), input: input, animated: false)
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 420, height: 120), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance)
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 120))
        window.contentView = root
        scope.root(root)
        let chip = TerminalSizedForChip()
        chip.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(chip)
        NSLayoutConstraint.activate([
            chip.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            chip.topAnchor.constraint(equalTo: root.topAnchor, constant: 20),
        ])
        chip.show(TerminalSizedFor(deviceName: "Maya's iPhone", deviceKind: "iphone", sameDevice: false,
                                   grid: TerminalGridSize(columns: 54, rows: 44), symbol: "iphone"))
        window.orderFrontRegardless()
        root.layoutSubtreeIfNeeded()
        CATransaction.flush()
        return Mounted(window: window, scope: scope, chip: chip)
    }

    private static func numbers(in chip: NSView) throws -> ChromeLabel {
        func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
        return try #require(all(chip).compactMap { $0 as? ChromeLabel }.first)
    }

    /// The luminance of the label's brightest and darkest drawn (at least half opaque) pixels in a cached
    /// drawing of the chip.
    private static func inkRange(of button: NSView, in chip: NSView) throws -> (min: Double, max: Double) {
        let rep = try #require(chip.bitmapImageRepForCachingDisplay(in: chip.bounds))
        chip.cacheDisplay(in: chip.bounds, to: rep)
        let rect = button.convert(button.bounds, to: chip).insetBy(dx: 1, dy: 2)
        let scale = Double(rep.pixelsWide) / Double(chip.bounds.width)
        var low = 1.0, high = 0.0
        for y in Int(rect.minY * scale)..<Int(rect.maxY * scale) {
            for x in Int(rect.minX * scale)..<Int(rect.maxX * scale) {
                // Bitmap rows run top-down; the chip is not flipped.
                guard let c = rep.colorAt(x: x, y: rep.pixelsHigh - 1 - y)?.usingColorSpace(.sRGB) else { continue }
                // Liquid Glass composites only on screen, so the cached drawing is clear between the
                // glyphs; a clear pixel reads as black and would pass the light theme's dark-ink check
                // whatever the digits' color. Only the drawn ink counts.
                guard c.alphaComponent >= 0.5 else { continue }
                let l = 0.2126 * Double(c.redComponent) + 0.7152 * Double(c.greenComponent) + 0.0722 * Double(c.blueComponent)
                low = min(low, l)
                high = max(high, l)
            }
        }
        return (low, high)
    }

    @Test func aDarkThemeInALightWindowDrawsLightNumbers() throws {
        let mounted = try Self.mount(themeBackground: 0x1E1E1E, foreground: 0xD4D4D4, window: .aqua)
        defer { mounted.window.close() }
        let ink = try Self.inkRange(of: Self.numbers(in: mounted.chip), in: mounted.chip)
        #expect(ink.max > 0.45, "the brightest ink in 54×44 is \(ink.max): it is not readable on the dark chip")
    }

    @Test func aLightThemeInADarkWindowDrawsDarkNumbers() throws {
        let mounted = try Self.mount(themeBackground: 0xFAFAFA, foreground: 0x222222, window: .darkAqua)
        defer { mounted.window.close() }
        let ink = try Self.inkRange(of: Self.numbers(in: mounted.chip), in: mounted.chip)
        #expect(ink.min < 0.4, "the darkest ink in 54×44 is \(ink.min): it is not readable on the light chip")
    }
}
