#if os(iOS)
import CmuxMetalTranscriptCore
import UIKit

/// A press on a transcript control (`PlacedControl`), as a UIButton in a scroll view behaves: shown pressed while
/// the finger is on it, fired by a lift over it, given up when the touch turns into a scroll. It never stops the
/// scroll view's pan or the text interaction (they recognize beside it); a scroll that starts ends the press.
final class TranscriptControlPress: UIGestureRecognizer, UIGestureRecognizerDelegate {
    private weak var host: MetalTranscriptUIView?
    /// The control the finger went down on.
    private var pressed: TranscriptControlRef?
    /// The control the lift fired, read by the action.
    private(set) var fired: TranscriptControlRef?
    private var start: CGPoint = .zero

    init(host: MetalTranscriptUIView) {
        self.host = host
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesEnded = false
        delegate = self
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard pressed == nil, touches.count == 1, let touch = touches.first, let host,
              let control = host.surface.viewport.control(at: touch.location(in: host)) else {
            // Not on a control, or a second finger: not a press.
            state = .failed
            return
        }
        pressed = control
        start = touch.location(in: host)
        host.showPress(control, down: true)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let pressed, let touch = touches.first, let host else { return }
        let point = touch.location(in: host)
        // Past the slop the touch is a scroll (the scroll view takes it): the press ends.
        if hypot(point.x - start.x, point.y - start.y) > 10 {
            state = .failed
            return
        }
        host.showPress(pressed, down: host.surface.viewport.control(at: point) == pressed)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let pressed, let touch = touches.first, let host,
              host.surface.viewport.control(at: touch.location(in: host)) == pressed else {
            state = .failed
            return
        }
        fired = pressed
        state = .recognized
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        state = .failed
    }

    override func reset() {
        super.reset()
        if pressed != nil { host?.showPress(nil, down: false) }
        pressed = nil
    }

    /// A scroll began: the press is not a tap any more.
    func cancelPress() {
        guard pressed != nil else { return }
        isEnabled = false
        isEnabled = true
    }
}

/// A transcript control as VoiceOver sees it: a button; activating it runs the control's action.
final class TranscriptControlElement: UIAccessibilityElement {
    var press: (() -> Void)?

    override func accessibilityActivate() -> Bool {
        guard let press else { return false }
        press()
        return true
    }
}

extension MetalTranscriptUIView {
    /// The pressed fill while a finger is on a control (iOS has no hover: the control shows only while pressed).
    func showPress(_ control: TranscriptControlRef?, down: Bool) {
        surface.hoveredControl = down ? control : nil
        surface.controlPressed = down && control != nil
        setNeedsRedraw()
    }

    @objc func controlTapped(_ gesture: TranscriptControlPress) {
        guard gesture.state == .recognized, let ref = gesture.fired else { return }
        runControl(ref)
    }

    /// Hands the control's action to the host, with the control's frame (this view's coordinates) to anchor a menu.
    func runControl(_ ref: TranscriptControlRef) {
        guard let (itemID, control) = surface.document.control(ref) else { return }
        let top = surface.lastVisible.first { $0.index == ref.block }.map { CGFloat($0.y) }
            ?? CGFloat(surface.document.top(of: ref.block) - surface.viewport.offset)
        controlFrame = control.rect.offsetBy(dx: 0, dy: top)
        controlBlock = ref.block
        onControl?(itemID, control.action)
    }

    /// Each visible control as a VoiceOver button, beside the text elements (one with no words is part of its row's).
    func controlElements() -> [UIAccessibilityElement] {
        var elements: [UIAccessibilityElement] = []
        for visible in surface.lastVisible {
            for (index, control) in visible.block.controls.enumerated() where !control.label.isEmpty {
                let ref = TranscriptControlRef(block: visible.index, index: index)
                let element = TranscriptControlElement(accessibilityContainer: self)
                element.accessibilityLabel = control.label
                element.accessibilityTraits = .button
                element.accessibilityFrameInContainerSpace = control.rect.offsetBy(dx: 0, dy: CGFloat(visible.y))
                element.press = { [weak self] in self?.runControl(ref) }
                elements.append(element)
            }
        }
        return elements
    }
}
#endif
