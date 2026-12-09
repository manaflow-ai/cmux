import AppKit
import CmuxAndroidEmulator
import SwiftUI

/// Renders the live emulator display and turns mouse/keyboard input into touches and keys.
struct AndroidEmulatorScreenView: NSViewRepresentable {
    let coordinator: AndroidEmulatorPaneCoordinator
    let allowsPointerInput: Bool
    let onRequestPanelFocus: () -> Void

    func makeNSView(context: Context) -> AndroidEmulatorScreenNSView {
        let view = AndroidEmulatorScreenNSView()
        view.coordinator = coordinator
        view.onRequestPanelFocus = onRequestPanelFocus
        return view
    }

    func updateNSView(_ view: AndroidEmulatorScreenNSView, context: Context) {
        view.coordinator = coordinator
        view.allowsPointerInput = allowsPointerInput
        view.onRequestPanelFocus = onRequestPanelFocus
        view.display(frame: coordinator.frame, deviceSize: coordinator.deviceSize)
    }
}

@MainActor
final class AndroidEmulatorScreenNSView: NSView {
    weak var coordinator: AndroidEmulatorPaneCoordinator?
    var allowsPointerInput = true
    var onRequestPanelFocus: (() -> Void)?
    private var deviceSize: CGSize = .zero
    private var isTouching = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.contentsGravity = .resizeAspect
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.magnificationFilter = .linear
        layer?.minificationFilter = .trilinear
        setAccessibilityRole(.image)
        setAccessibilityLabel(String(localized: "androidEmulator.screen.accessibility", defaultValue: "Android Emulator screen", bundle: .main))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func display(frame image: CGImage?, deviceSize: CGSize) {
        self.deviceSize = deviceSize
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.contents = image
        CATransaction.commit()
        reportStreamSize()
    }

    override func layout() {
        super.layout()
        reportStreamSize()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        layer?.contentsScale = window?.backingScaleFactor ?? 2
        reportStreamSize()
    }

    private var viewport: AndroidEmulatorViewport {
        AndroidEmulatorViewport(deviceSize: deviceSize, viewSize: bounds.size)
    }

    private func reportStreamSize() {
        guard deviceSize.width > 0, bounds.width > 0 else { return }
        let scale = window?.backingScaleFactor ?? 2
        coordinator?.updateStreamSize(viewport.streamPixelSize(backingScale: scale))
    }

    // MARK: Pointer → touch

    private func devicePoint(for event: NSEvent, clamp: Bool) -> CGPoint? {
        viewport.devicePoint(forViewPoint: convert(event.locationInWindow, from: nil), clamp: clamp)
    }

    override func mouseDown(with event: NSEvent) {
        onRequestPanelFocus?()
        window?.makeFirstResponder(self)
        guard allowsPointerInput, let point = devicePoint(for: event, clamp: false) else { return }
        isTouching = true
        coordinator?.touch(at: point, pressed: true)
    }

    override func mouseDragged(with event: NSEvent) {
        guard isTouching, let point = devicePoint(for: event, clamp: true) else { return }
        coordinator?.touch(at: point, pressed: true)
    }

    override func mouseUp(with event: NSEvent) {
        guard isTouching else { return }
        isTouching = false
        if let point = devicePoint(for: event, clamp: true) {
            coordinator?.touch(at: point, pressed: false)
        }
    }

    override func scrollWheel(with event: NSEvent) {
        // Two-finger scroll becomes a short drag so lists scroll naturally.
        // Only real finger movement: momentum events would queue a stream of overlapping swipes.
        guard allowsPointerInput, !isTouching, event.momentumPhase.isEmpty,
              let start = devicePoint(for: event, clamp: false),
              let coordinator, abs(event.scrollingDeltaY) > 0.5 || abs(event.scrollingDeltaX) > 0.5,
              event.phase == .began || event.phase == .changed || event.phase == [] else { return }
        let factor = viewport.scale > 0 ? 1 / viewport.scale : 1
        let distance = CGPoint(x: event.scrollingDeltaX * factor * 6, y: event.scrollingDeltaY * factor * 6)
        let end = CGPoint(
            x: min(max(0, start.x + distance.x), deviceSize.width - 1),
            y: min(max(0, start.y + distance.y), deviceSize.height - 1)
        )
        coordinator.swipeFromScroll(from: start, to: end, milliseconds: 120)
    }

    // MARK: Keyboard

    private static let specialKeys: [UInt16: AndroidEmulatorKey] = [
        36: .enter, 76: .enter, 51: .backspace, 117: .delete, 48: .tab, 53: .escape,
        123: .arrowLeft, 124: .arrowRight, 125: .arrowDown, 126: .arrowUp,
    ]

    override func keyDown(with event: NSEvent) {
        guard let coordinator else { return super.keyDown(with: event) }
        if event.modifierFlags.contains(.command) { return super.keyDown(with: event) }
        if let key = Self.specialKeys[event.keyCode] {
            coordinator.pressFromKeyboard(key)
        } else if let text = event.characters, !text.isEmpty,
                  text.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) {
            coordinator.typeFromKeyboard(text)
        } else {
            super.keyDown(with: event)
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self, event.modifierFlags.contains(.command),
              event.charactersIgnoringModifiers == "v",
              let text = NSPasteboard.general.string(forType: .string) else {
            return super.performKeyEquivalent(with: event)
        }
        coordinator?.typeFromKeyboard(text)
        return true
    }
}
