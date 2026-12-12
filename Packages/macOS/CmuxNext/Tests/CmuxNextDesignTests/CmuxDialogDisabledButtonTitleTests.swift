import AppKit
@testable import CmuxNextDesign
import Testing

/// A disabled dialog button still shows its title (the Add Server card's Approve while no server is found, Add
/// Machine's Adding… while it runs). AppKit must not repaint the title in the system's disabled ink, which on the
/// button's own fill reads as no title at all (lawrence-2 shots, 2026-11-17).
@MainActor
struct CmuxDialogDisabledButtonTitleTests {
    @Test(arguments: [NSAppearance.Name.darkAqua, .aqua], [CmuxDialogButton.Role.default, .cancel])
    func aDisabledButtonDrawsItsTitleInItsOwnInk(_ appearance: NSAppearance.Name, _ role: CmuxDialogButton.Role) throws {
        let enabled = try Self.render(CmuxDialogButton(id: "approve", title: "Approve", role: role), appearance)
        let disabled = try Self.render(CmuxDialogButton(id: "approve", title: "Approve", role: role, isEnabled: false), appearance)
        #expect(enabled.titlePixels > 40, "the enabled title draws")
        #expect(disabled.titlePixels > 40, "\(appearance.rawValue) \(role): the disabled title draws in its own ink")
    }

    private static func render(_ button: CmuxDialogButton, _ appearance: NSAppearance.Name) throws -> (titlePixels: Int) {
        let view = CmuxDialogButtonView(button, hint: nil, target: nil, action: #selector(NSObject.description))
        view.appearance = NSAppearance(named: appearance)
        view.frame = NSRect(x: 0, y: 0, width: 140, height: 26)
        view.alphaValue = 1
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        func pixel(_ x: Int, _ y: Int) -> [Int] {
            var value = [Int](repeating: 0, count: 4)
            rep.getPixel(&value, atX: x, y: y)
            return value
        }
        // The button's own fill (or nothing) at its leading edge, mid height: what is not the title.
        let ground = pixel(4, rep.pixelsHigh / 2)
        var titlePixels = 0
        // Exclude the rounded edge so only title ink differs from the button's own ground.
        for y in 3..<(rep.pixelsHigh - 3) {
            for x in 8..<(rep.pixelsWide - 8) {
                let value = pixel(x, y)
                if zip(value, ground).contains(where: { abs($0 - $1) > 48 }) { titlePixels += 1 }
            }
        }
        return (titlePixels: titlePixels)
    }
}
