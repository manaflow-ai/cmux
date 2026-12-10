import AppKit

/// A click on the character opens the Chief. A drag moves the window without activating the app.
final class ChiefMiniMascotView: NSView {
    private let openChief: () -> Void
    private let makeMenu: () -> NSMenu?
    private var press: (pointer: CGPoint, origin: CGPoint)?
    private(set) var isDragging = false
    var onDrop: (() -> Void)?

    init(label: String, open: @escaping () -> Void, menu: @escaping () -> NSMenu?) {
        openChief = open
        makeMenu = menu
        super.init(frame: .zero)
        wantsLayer = true
        layer?.contents = Bundle.module.image(forResource: "ChiefMascotOrb")
        layer?.contentsGravity = .resizeAspect
        layer?.magnificationFilter = .nearest
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(label)
        toolTip = label
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func menu(for event: NSEvent) -> NSMenu? { makeMenu() }

    override func accessibilityPerformPress() -> Bool {
        openChief()
        return true
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) {
            if let menu = menu(for: event) { NSMenu.popUpContextMenu(menu, with: event, for: self) }
            return
        }
        guard let window else { return }
        press = (NSEvent.mouseLocation, window.frame.origin)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let press, let window else { return }
        let pointer = NSEvent.mouseLocation
        guard isDragging || ChiefPetPlacement.isDrag(from: press.pointer, to: pointer) else { return }
        isDragging = true
        window.setFrameOrigin(CGPoint(x: (press.origin.x + pointer.x - press.pointer.x).rounded(),
                                      y: (press.origin.y + pointer.y - press.pointer.y).rounded()))
    }

    override func mouseUp(with event: NSEvent) {
        guard press != nil else { return }
        press = nil
        let dragged = isDragging
        isDragging = false
        if dragged {
            onDrop?()
        } else if bounds.contains(convert(event.locationInWindow, from: nil)) {
            openChief()
        }
    }
}
