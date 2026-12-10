public import AppKit
import CmuxNextCompat

/// The optional Chief window keeps its spot on each display and leaves the current app in front until clicked.
public final class ChiefMiniPanel: NSPanel {
    private static let size = CGSize(width: 88, height: 80)
    private let placement: ChiefPetPlacement
    private var screenObserver: MainActorObservation?
    private let mascot: ChiefMiniMascotView

    public init(label: String, defaults: UserDefaults = .standard, open: @escaping () -> Void, menu: @escaping () -> NSMenu?) {
        placement = ChiefPetPlacement(defaults: defaults)
        mascot = ChiefMiniMascotView(label: label, open: open, menu: menu)
        super.init(
            contentRect: CGRect(origin: .zero, size: Self.size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isFloatingPanel = true
        level = .floating
        hidesOnDeactivate = false
        canHide = false
        sharingType = .none
        isReleasedWhenClosed = false
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        setAccessibilityIdentifier("cmux.chiefPet")
        contentView = mascot
        mascot.onDrop = { [weak self] in self?.savePosition() }
        screenObserver = MainActorObservation(NSApplication.didChangeScreenParametersNotification) { [weak self] in
            self?.keepOnScreen()
        }
    }

    override public var canBecomeKey: Bool { false }
    override public var canBecomeMain: Bool { false }

    public func present() {
        guard !isVisible else { return }
        let point = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(point) }) ?? NSScreen.main {
            let saved = placement.origin(onDisplay: ChiefPetPlacement.display(screen))
            setFrame(ChiefPetPlacement.frame(saved: saved, size: Self.size, in: screen.visibleFrame), display: false)
        }
        orderFrontRegardless()
    }

    private func keepOnScreen() {
        guard isVisible, !mascot.isDragging, let screen = screen ?? NSScreen.main else { return }
        let origin = ChiefPetPlacement.clamped(frame.origin, size: frame.size, in: screen.visibleFrame)
        if origin != frame.origin { setFrameOrigin(origin) }
    }

    private func savePosition() {
        keepOnScreen()
        if let screen { placement.save(frame.origin, onDisplay: ChiefPetPlacement.display(screen)) }
    }
}
