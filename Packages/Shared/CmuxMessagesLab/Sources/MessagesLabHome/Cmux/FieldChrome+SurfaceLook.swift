import AppKit

/// cmux (Aziz 2026-12-16, the non-glass Chief surfaces): the message box without glass. A non-glass
/// ``HomeSurfaceLook`` hides the three glass containers (the field's, the "+" button's and the
/// emoji button's) and the key-window rims, and draws an opaque plate in each glass's place; the
/// "+" and emoji buttons move onto their plates (the glass was their only parent) and back for glass.
/// The plates follow the glass frames, which the field's layout still sets: the pane calls
/// ``follow()`` right after it places the field (`HostView.placeNativeViews`).
@MainActor
final class FieldSurfacePlates {
    let field = HomeSurfacePlateView()
    let plus = HomeSurfacePlateView()
    let emoji = HomeSurfacePlateView()
    private weak var chrome: FieldChrome?
    private(set) var look: HomeSurfaceLook = .glass

    init(chrome: FieldChrome) {
        self.chrome = chrome
        for p in [field, plus, emoji] {
            p.isHidden = true
            chrome.addSubview(p, positioned: .below, relativeTo: chrome.subviews.first)
        }
    }

    /// A click on a moved button (the vendored hit test asks first, `cmux:` there).
    func hit(_ point: CGPoint) -> NSView? {
        guard look != .glass, let chrome else { return nil }
        for (plate, button) in [(plus, chrome.plus), (emoji, chrome.emoji)] where !plate.isHidden && plate.frame.contains(point) {
            return button
        }
        return nil
    }

    func apply(_ look: HomeSurfaceLook, background: NSColor, light: Bool) {
        guard let chrome else { return }
        self.look = look
        let glass = look == .glass
        for c in [chrome.container, chrome.emojiContainer, chrome.fieldContainer] as [NSView] where c.isHidden == glass { c.isHidden = !glass }
        // The rims' own view's layer (GlassKeyFix shows and hides its layers with the window's key state).
        if let rims = chrome.keyFix.layers.first?.superlayer, rims.isHidden == glass { rims.isHidden = !glass }
        // The "+" and emoji buttons live on the glass for glass, on their plates for the other looks.
        for (g, plate, button) in [(chrome.plusGlass, plus, chrome.plus), (chrome.emojiGlass, emoji, chrome.emoji)] as [(any LabGlassSurface, HomeSurfacePlateView, NSButton)] {
            if glass {
                if g.contentView !== button { g.contentView = button }
            } else if button.superview !== plate {
                g.contentView = nil
                // The glass laid the button out with constraints; on a plate its frame is the plate's
                // bounds (without this it sat at its intrinsic size in the plate's corner).
                button.translatesAutoresizingMaskIntoConstraints = true
                button.autoresizingMask = [.width, .height]
                plate.addSubview(button)
                button.frame = plate.bounds
            }
        }
        let fieldPaint = look.paint(.field, background: background, light: light)
        let buttonPaint = look.paint(.button, background: background, light: light)
        field.apply(fieldPaint, radius: chrome.field.cornerRadius)
        plus.apply(buttonPaint, radius: chrome.plusGlass.cornerRadius)
        emoji.apply(buttonPaint, radius: chrome.emojiGlass.cornerRadius)
        let tint: NSColor = light ? .black : .white
        for b in [chrome.plus, chrome.emoji] where b.contentTintColor != tint { b.contentTintColor = tint }
        follow()
    }

    /// Places each plate on its glass's frame (in the chrome's coordinates) and its button inside it.
    func follow() {
        guard let chrome else { return }
        let glass = look == .glass
        for (g, plate, button) in [(chrome.field, field, nil), (chrome.plusGlass, plus, chrome.plus), (chrome.emojiGlass, emoji, chrome.emoji)]
            as [(any LabGlassSurface, HomeSurfacePlateView, NSButton?)] {
            let shown = !glass && !g.isHidden
            if plate.isHidden == shown { plate.isHidden = !shown }
            guard shown else { continue }
            let r = chrome.rect(of: g)
            if plate.frame != r { plate.frame = r; plate.needsLayout = true }
            if let button, button.superview === plate, button.frame != plate.bounds { button.frame = plate.bounds }
        }
    }
}

extension FieldChrome {
    /// The message box's look (``HomeSurfaceLook``), live; glass is the vendored glass as it is.
    func applySurfaceLook(_ look: HomeSurfaceLook, background: NSColor, light: Bool) {
        if surfacePlates == nil, look == .glass { return }
        let plates = surfacePlates ?? FieldSurfacePlates(chrome: self)
        surfacePlates = plates
        plates.apply(look, background: background, light: light)
    }
}
