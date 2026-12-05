import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextTerminal
import CmuxNextTestSupport
import Foundation
import Testing

/// The "Sized for" chip is a pill (Lawrence, Dec 4: like classic's size chip), and concentric with the corner it sits in, and Take over with the chip
/// (user, Nov 9: "the chip looks ugly like we need it to be concentric", "take over button needs to
/// be concentric"). The chip sits ``Metrics/panelInset`` inside the terminal pane's bottom-trailing
/// corner, so its radius is the pane's corner (the main pane's, concentric with the window, or a
/// floating pane's card) less that inset; Take over sits the same gap from the chip's top, bottom
/// and trailing edges, and its radius is the chip's less that gap.
@MainActor @Suite(.serialized, .closesItsWindows) struct TerminalSizedForChipConcentricTests {
    private static func mountedChip() throws -> (NSWindow, TerminalSizedForChip, NSButton) {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 460, height: 120), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 460, height: 120))
        window.contentView = root
        let chip = TerminalSizedForChip()
        root.addSubview(chip)
        chip.show(TerminalSizedFor(deviceName: "Maya's iPhone", deviceKind: "iphone", sameDevice: false,
                                   grid: TerminalGridSize(columns: 54, rows: 44)))
        chip.frame = CGRect(origin: CGPoint(x: 20, y: 20), size: chip.fittingSize)
        chip.layoutSubtreeIfNeeded()
        func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
        let button = try #require(all(chip).compactMap { $0 as? NSButton }.first)
        return (window, chip, button)
    }

    /// A pill, as classic's size chip (Lawrence, Dec 4).
    @Test func theChipIsAPill() throws {
        let (window, chip, _) = try Self.mountedChip()
        defer { window.close() }
        #expect(chip.layer?.cornerRadius == chip.bounds.height / 2,
                "chip radius \(chip.layer?.cornerRadius ?? -1), height \(chip.bounds.height)")
    }

    @Test func takeOverIsConcentricWithTheChip() throws {
        let (window, chip, button) = try Self.mountedChip()
        defer { window.close() }
        let frame = button.convert(button.bounds, to: chip)
        let top = chip.bounds.maxY - frame.maxY
        let bottom = frame.minY - chip.bounds.minY
        let trailing = chip.bounds.maxX - frame.maxX
        #expect(top == bottom && bottom == trailing, "Take over's gaps: top \(top), bottom \(bottom), trailing \(trailing)")
        let chipRadius = chip.layer?.cornerRadius ?? 0
        #expect(button.layer?.cornerRadius == max(0, chipRadius - trailing),
                "Take over radius \(button.layer?.cornerRadius ?? -1), chip \(chipRadius) less gap \(trailing)")
    }

    /// The rule in numbers: the chip is half its height, Take over the chip less the gap.
    @Test(arguments: [
        (height: CGFloat(24), gap: CGFloat(3), chip: CGFloat(12), button: CGFloat(9)),
        (height: 20, gap: 3, chip: 10, button: 7),
        (height: 4, gap: 3, chip: 2, button: 0),
    ])
    func radiiNestByTheGap(_ c: (height: CGFloat, gap: CGFloat, chip: CGFloat, button: CGFloat)) {
        let radii = TerminalSizedForChip.cornerRadii(chipHeight: c.height, buttonGap: c.gap)
        #expect(radii.chip == c.chip)
        #expect(radii.button == c.button)
    }
}
