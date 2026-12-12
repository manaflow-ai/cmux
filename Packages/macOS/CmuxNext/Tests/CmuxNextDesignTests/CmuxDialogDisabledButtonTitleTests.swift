import AppKit
@testable import CmuxNextDesign
import Testing

/// A disabled dialog button draws its title in its own dimmed palette instead of AppKit's
/// disabled ink, which can disappear against the fill (Add Server's Approve, Add Machine's Adding…).
@MainActor
struct CmuxDialogDisabledButtonTitleTests {
    @Test(arguments: [NSAppearance.Name.darkAqua, .aqua], [CmuxDialogButton.Role.default, .cancel])
    func aDisabledButtonDrawsItsTitleInItsOwnInk(_ appearance: NSAppearance.Name, _ role: CmuxDialogButton.Role) throws {
        let disabled = Self.makeView(CmuxDialogButton(id: "approve", title: "Approve", role: role, isEnabled: false), appearance)
        let reference = Self.makeView(CmuxDialogButton(id: "approve", title: "Approve", role: role), appearance)
        // Use the same fill and attributed title with the enabled AppKit drawing path.
        reference.layer?.backgroundColor = disabled.layer?.backgroundColor
        reference.attributedTitle = disabled.attributedTitle
        let expected = try Self.render(reference)
        reference.attributedTitle = NSAttributedString(string: "")
        let ground = try Self.render(reference)
        let actual = try Self.render(disabled)

        let inked = zip(expected, ground).filter { Self.differs($0.0, $0.1) }.count
        let changed = zip(expected, actual).filter { Self.differs($0.0, $0.1) }.count
        #expect(inked > 40, "the reference title draws")
        #expect(changed * 10 < inked, "\(appearance.rawValue) \(role): \(changed) pixels differ from the button's own ink")
    }

    private static func differs(_ lhs: [Int], _ rhs: [Int]) -> Bool {
        zip(lhs, rhs).contains { abs($0.0 - $0.1) > 48 }
    }

    private static func makeView(_ button: CmuxDialogButton, _ appearance: NSAppearance.Name) -> CmuxDialogButtonView {
        let view = CmuxDialogButtonView(button, hint: nil, target: nil, action: #selector(NSObject.description))
        view.appearance = NSAppearance(named: appearance)
        view.frame = NSRect(x: 0, y: 0, width: 140, height: 26)
        return view
    }

    private static func render(_ view: CmuxDialogButtonView) throws -> [[Int]] {
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        var pixels: [[Int]] = []
        for y in 0..<rep.pixelsHigh {
            for x in 0..<rep.pixelsWide {
                var value = [Int](repeating: 0, count: rep.samplesPerPixel)
                rep.getPixel(&value, atX: x, y: y)
                pixels.append(value)
            }
        }
        return pixels
    }
}
