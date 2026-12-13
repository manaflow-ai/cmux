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
        #expect(enabled > 40, "the enabled title draws")
        #expect(disabled > 40, "\(appearance.rawValue) \(role): the disabled title draws in its own ink")
    }

    private static func render(_ button: CmuxDialogButton, _ appearance: NSAppearance.Name) throws -> Int {
        let view = CmuxDialogButtonView(button, hint: nil, target: nil, action: #selector(NSObject.description))
        view.appearance = NSAppearance(named: appearance)
        view.frame = NSRect(x: 0, y: 0, width: 140, height: 26)
        view.alphaValue = 1
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        // Match the resolved title color for this role and appearance. A generic contrast-to-ground count also
        // includes the rounded border and can pass when AppKit paints a wrong system-disabled gray.
        let expectedInk = try #require(view.look.title.nsColor.usingColorSpace(.sRGB))
        var titlePixels = 0
        for y in 3..<(rep.pixelsHigh - 3) {
            for x in 8..<(rep.pixelsWide - 8) {
                guard let value = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                let drift = max(abs(value.redComponent - expectedInk.redComponent),
                                abs(value.greenComponent - expectedInk.greenComponent),
                                abs(value.blueComponent - expectedInk.blueComponent))
                if value.alphaComponent > 0.85, drift < 0.12 { titlePixels += 1 }
            }
        }
        return titlePixels
    }
}
