import AppKit
import CmuxTheme
@testable import CmuxNextDesign
import Testing

/// A disabled dialog button still draws its title in the theme's ink. The disabled look dims both the fill
/// and the title while keeping them legible together.
@MainActor
struct CmuxDialogDisabledButtonTitleTests {
    @Test(arguments: [NSAppearance.Name.darkAqua, .aqua], [CmuxDialogButton.Role.default, .cancel])
    func aDisabledButtonDrawsItsTitleInItsOwnInk(_ appearance: NSAppearance.Name, _ role: CmuxDialogButton.Role) throws {
        let dark = appearance == .darkAqua
        let input = ThemeInput(background: ThemeRGB(hex: dark ? 0x1E1E1E : 0xFFFFFF),
                               foreground: ThemeRGB(hex: dark ? 0xE6E6E6 : 0x1D1D1F))
        let scope = ThemeScope(level: .room)
        scope.setOverride(ThemeSpec("Disabled button title"), input: input, animated: false)
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 140, height: 26))
        scope.root(container)

        let button = CmuxDialogButton(id: "approve", title: "Approve", role: role)
        let view = CmuxDialogButtonView(button, hint: nil, target: nil, action: #selector(NSObject.description))
        view.frame = container.bounds
        container.addSubview(view)
        view.isEnabled = false
        let ink = view.look.title
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)

        var titlePixels = 0
        // The title is centered. Sample inside the rounded edges and count the cores of its strokes.
        for y in (rep.pixelsHigh / 8)..<(rep.pixelsHigh * 7 / 8) {
            for x in (rep.pixelsWide / 8)..<(rep.pixelsWide * 7 / 8) {
                guard let color = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), color.alphaComponent > 0.9 else { continue }
                let drift = max(abs(color.redComponent - ink.red), abs(color.greenComponent - ink.green),
                                abs(color.blueComponent - ink.blue))
                if drift < 0.08 { titlePixels += 1 }
            }
        }
        #expect(titlePixels > 20, "\(appearance.rawValue) \(role): \(titlePixels) pixels paint the disabled title's ink")
    }
}
