import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextTerminal
import CmuxNextTestSupport
import Foundation
import Testing

/// The dimensions chip is a Liquid Glass pill (Aziz, 2026-12-05: "this needs to be rounded and look
/// better liquid glassy pill", "should match cmux classic exactly"): a capsule of the shared chip glass,
/// with classic's glyph-and-label capsule's metrics (`CopyConfirmationCapsule`, classic
/// Sources/TerminalCopyConfirmationView.swift:143). Its 22 pt box with a 4 pt corner and an opaque
/// elevated fill (bec04d67) is what the screenshot showed.
@MainActor @Suite(.serialized, .closesItsWindows) struct TerminalSizedForChipPillTests {
    private static func mountedChip() -> (NSWindow, TerminalSizedForChip) {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 460, height: 120), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 460, height: 120))
        window.contentView = root
        let chip = TerminalSizedForChip()
        root.addSubview(chip)
        chip.show(TerminalSizedFor(deviceName: "Maya's iPhone", deviceKind: "iphone", sameDevice: false,
                                   grid: TerminalGridSize(columns: 54, rows: 44), symbol: "iphone"))
        chip.frame = CGRect(origin: CGPoint(x: 20, y: 20), size: chip.fittingSize)
        chip.layoutSubtreeIfNeeded()
        return (window, chip)
    }

    /// A capsule: the glass's corner is half the chip's height, on the glass and on the hover fill.
    @Test func theChipIsACapsule() throws {
        let (window, chip) = Self.mountedChip()
        defer { window.close() }
        let surface = try #require(chip.surface, "the chip draws on glass once it shows")
        #expect(chip.bounds.height == TerminalSizedForChip.height)
        #expect(surface.frame == chip.bounds)
        #expect(surface.cornerRadius == chip.bounds.height / 2,
                "glass corner \(surface.cornerRadius) on a \(chip.bounds.height) pt chip: not a pill")
        #expect(chip.bounds.width > chip.bounds.height, "the pill is wider than tall")
    }

    /// Glass, never the old solid box: the chip paints no fill or border of its own; its ground is the
    /// shared overlay glass at the chip level (the theme's tint, as tooltips and shortcut hint chips).
    @Test func theChipIsGlassNotASolidBox() throws {
        let (window, chip) = Self.mountedChip()
        defer { window.close() }
        let surface = try #require(chip.surface)
        #expect(chip.layer?.backgroundColor == nil || chip.layer?.backgroundColor?.alpha == 0,
                "the chip's own layer paints a fill: \(String(describing: chip.layer?.backgroundColor))")
        #expect((chip.layer?.borderWidth ?? 0) == 0, "the chip's own layer draws a border")
        #expect(surface.tintLevel == .chip)
        #expect(surface.tone == .theme)
        if Glass.isLiquidGlassAvailable, !ReduceTransparency.shared.isEnabled {
            #expect(surface.material == .liquidGlass)
        }
    }

    /// Classic's glyph-and-label capsule, in numbers: 10 pt either side, 5 pt between glyph and digits,
    /// 5 pt above and below the digits' line, 11 pt digits with even widths.
    @Test func theMetricsAreClassicsCapsules() throws {
        let (window, chip) = Self.mountedChip()
        defer { window.close() }
        func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
        let stack = try #require(all(chip).compactMap { $0 as? NSStackView }.first)
        #expect(stack.edgeInsets.left == 10 && stack.edgeInsets.right == 10)
        #expect(stack.spacing == 5)
        #expect(TerminalSizedForChip.height == (TypeScale.captionLineHeight + 10).rounded(.up))
        let label = try #require(all(chip).compactMap { $0 as? ChromeLabel }.first)
        #expect(label.font?.pointSize == TypeScale.caption)
        let glyph = try #require(all(chip).compactMap { $0 as? NSImageView }.first)
        #expect(glyph.symbolConfiguration != nil, "the glyph draws at the pill's symbol size and weight")
        // Even digit widths: "11×11" and "88×88" are as wide, so a size change does not jiggle the chip.
        let font = try #require(label.font)
        let narrow = ("11" as NSString).size(withAttributes: [.font: font]).width
        let wide = ("88" as NSString).size(withAttributes: [.font: font]).width
        #expect(abs(narrow - wide) < 0.01)
    }

    /// The whole chip is the button (Aziz, 2026-12-04: clicking it opens Connected Devices): a click
    /// anywhere on it, or VoiceOver's press, opens it once; outside the chip nothing does.
    @Test func theWholeChipOpensConnectedDevices() {
        let (window, chip) = Self.mountedChip()
        defer { window.close() }
        var opened = 0
        chip.onOpen = { opened += 1 }
        let inside = CGPoint(x: chip.frame.minX + 2, y: chip.frame.midY)
        #expect(chip.hitTest(inside) === chip, "the glyph's side of the chip takes the click")
        #expect(chip.hitTest(CGPoint(x: chip.frame.maxX - 2, y: chip.frame.midY)) === chip, "so does the numbers' side")
        #expect(chip.hitTest(CGPoint(x: chip.frame.maxX + 4, y: chip.frame.midY)) == nil)
        #expect(chip.accessibilityPerformPress())
        #expect(opened == 1)
        chip.show(nil)
        #expect(chip.hitTest(inside) == nil, "a hidden chip takes no click")
        _ = chip.accessibilityPerformPress()
        #expect(opened == 1, "a hidden chip opens nothing")
    }

    /// It reads the grid this pane shows, after the glyph of the device that sets it.
    @Test func theChipReadsTheGrid() {
        let (window, chip) = Self.mountedChip()
        defer { window.close() }
        func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
        let labels = all(chip).compactMap { $0 as? ChromeLabel }.map(\.stringValue)
        #expect(labels == ["54×44"])
        #expect(all(chip).contains { ($0 as? NSImageView)?.image != nil }, "the device's glyph")
        #expect(chip.accessibilityLabel() == "Sized for Maya's iPhone · 54×44")
    }

    /// A chip size and the corner it takes.
    struct Corner: Sendable {
        let width: CGFloat
        let height: CGFloat
        let radius: CGFloat
    }

    /// The rule in numbers: half the shorter side, never below 0.
    @Test(arguments: [
        Corner(width: 70, height: 24, radius: 12),
        Corner(width: 90, height: 26, radius: 13),
        Corner(width: 10, height: 24, radius: 5),
        Corner(width: 0, height: 0, radius: 0),
    ])
    func theCornerIsHalfTheHeight(_ corner: Corner) {
        #expect(TerminalSizedForChip.cornerRadius(for: CGSize(width: corner.width, height: corner.height)) == corner.radius)
    }
}
