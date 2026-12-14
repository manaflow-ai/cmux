import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// A pinned row's pin that is its own Unpin (Leo 2026-11-29: "i can neither unpin by clicking the pin icon nor can i do
/// anything with right clicking the workspace. you cant unpin right now. let's just add in the animation/toggle preview
/// and the option to unpin pinned things to the existing logci"). A row control laid over the drawn pin takes the click:
/// under the pointer the pin fades out and the struck-through Unpin glyph fades in on the control's hover fill (the
/// toggle's preview), and a press runs the row's own Unpin, the action its menu and the palette run. At rest the
/// control draws nothing, so the pin keeps its frame, image and ink (the icon column and its tests read them).
@MainActor
final class SidebarPinToggle {
    let button: SidebarIconButton
    private weak var mark: NSView?
    /// The mark's opacity when no preview shows (the host's resting glyph opacity).
    var markRestAlpha: CGFloat = 1
    var onUnpin: (() -> Void)?

    init(over mark: NSView, label: String) {
        self.mark = mark
        button = SidebarIconButton.rowControl(icon: .browserToolbarUnpin, label: label)
        button.drawsIconOnlyOnHover = true
        button.isHidden = true
        button.onPress = { [weak self] in self?.onUnpin?() }
        button.onHoverChange = { [weak self] in self?.previewChanged() }
    }

    /// The Unpin preview shows: the pointer is on the pin of a row that offers Unpin.
    var isPreviewing: Bool { !button.isHidden && button.isHovering }

    /// The opacity the host gives its pin now: none while the preview draws in its place.
    var markAlpha: CGFloat { isPreviewing ? 0 : markRestAlpha }

    /// Shows the control centered on the pin's frame `pinFrame` (the host's coordinates) when `enabled`, at a row
    /// control's size so it takes the same click area as the row's other controls.
    func place(over pinFrame: CGRect, enabled: Bool) {
        let shown = enabled && pinFrame.width > 0 && onUnpin != nil
        if button.isHidden == shown { button.isHidden = !shown }
        if !shown, let mark, mark.alphaValue != markRestAlpha { mark.alphaValue = markRestAlpha }
        guard shown else { return }
        let side = max(SidebarStyle.controlSize, pinFrame.width)
        let scale = button.window?.backingScaleFactor ?? 2
        let snap = { (value: CGFloat) in (value * scale).rounded() / scale }
        button.frame = CGRect(x: snap(pinFrame.midX - side / 2), y: snap(pinFrame.midY - side / 2), width: side, height: side)
    }

    /// The pointer entered or left the pin: the pin and the Unpin glyph crossfade on the hover token (at once under
    /// Reduce Motion or with animations off).
    private func previewChanged() {
        guard let mark else { return }
        let fades = Motion.sidebar.duration(.hover) > 0
        if fades, let layer = button.layer {
            let transition = Motion.crossfadeAction
            transition.duration = Motion.sidebar.duration(.hover)
            transition.timingFunction = Motion.fadeCurve
            layer.add(transition, forKey: "cmux.pinTogglePreview")
        }
        mark.fadeOpacity(mark, to: markAlpha, fades: fades)
    }
}
