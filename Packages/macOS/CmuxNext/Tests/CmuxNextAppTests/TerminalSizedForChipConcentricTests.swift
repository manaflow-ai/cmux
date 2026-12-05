import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextTerminal
import CmuxNextTestSupport
import Foundation
import Testing

/// The dimensions chip is concentric with the corner it sits in (user, Nov 9: "the chip looks ugly like
/// we need it to be concentric"). It sits ``Metrics/panelInset`` inside the terminal pane's top-trailing
/// corner, so its radius is the pane's corner (the main pane's, concentric with the window, or a
/// floating pane's card) less that inset, at most half its height.
@MainActor @Suite(.serialized, .closesItsWindows) struct TerminalSizedForChipConcentricTests {
    /// The pane corner the chip nests in, by a1050's rule (ce0d819, 960894e).
    private static var paneCorner: CGFloat {
        Metrics.floatingPanes ? Metrics.floatingPaneCornerRadius
            : Metrics.mainPaneCornerRadius(windowCornerRadius: Metrics.standardWindowCornerRadius)
    }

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

    @Test func theChipIsConcentricWithThePaneCorner() {
        let (window, chip) = Self.mountedChip()
        defer { window.close() }
        let expected = min(max(0, Self.paneCorner - Metrics.panelInset), chip.bounds.height / 2)
        #expect(chip.layer?.cornerRadius == expected,
                "chip radius \(chip.layer?.cornerRadius ?? -1), pane corner \(Self.paneCorner) less inset \(Metrics.panelInset)")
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
        let labels = all(chip).compactMap { $0 as? NSTextField }.map(\.stringValue)
        #expect(labels == ["54×44"])
        #expect(all(chip).contains { ($0 as? NSImageView)?.image != nil }, "the device's glyph")
        #expect(chip.accessibilityLabel() == "Sized for Maya's iPhone · 54×44")
    }

    /// The rule in numbers: the chip's radius is the pane's less the inset, never below 0 or past half the chip.
    @Test(arguments: [
        (pane: CGFloat(10), inset: CGFloat(6), height: CGFloat(22), chip: CGFloat(4)),
        (pane: 12, inset: 6, height: 22, chip: 6),
        (pane: 4, inset: 6, height: 22, chip: 0),
        (pane: 40, inset: 6, height: 22, chip: 11),
    ])
    func radiusNestsByTheInset(_ c: (pane: CGFloat, inset: CGFloat, height: CGFloat, chip: CGFloat)) {
        #expect(TerminalSizedForChip.cornerRadius(paneCornerRadius: c.pane, chipInset: c.inset, chipHeight: c.height) == c.chip)
    }
}
