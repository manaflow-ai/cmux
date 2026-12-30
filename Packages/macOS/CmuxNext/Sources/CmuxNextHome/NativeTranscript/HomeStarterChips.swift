import AppKit
import CmuxNextDesign

/// Quiet, wrapping prompt chips. Alternate arrangements are exercised by the native gallery.
final class HomeStarterChips: NSView {
    private struct ColorKey: Equatable {
        let r: CGFloat
        let g: CGFloat
        let b: CGFloat
        let a: CGFloat

        init(_ color: NSColor) {
            let srgb = color.usingColorSpace(.sRGB) ?? color
            r = srgb.redComponent
            g = srgb.greenComponent
            b = srgb.blueComponent
            a = srgb.alphaComponent
        }
    }

    private struct RepaintKey: Equatable {
        let look: Look
        let scale: CGFloat
        let text: ColorKey
        let fill: ColorKey
        let cornerRadius: CGFloat
        let buttonCount: Int
    }

    private struct MeasureKey: Equatable {
        let width: CGFloat
        let look: Look
        let scale: CGFloat
        let buttonCount: Int
    }

    enum Look: String, CaseIterable { case wrapped, stacked, plain }
    var look: Look = .wrapped {
        didSet {
            if look != oldValue {
                cachedMeasure = nil
                appliedPlacedKey = nil
                needsLayout = true
                repaint()
            }
        }
    }
    private(set) var prompts: [String] = []
    private(set) var buttons: [NSButton] = []
    var onSend: (String) -> Void = { _ in }
    var isEnabled = true { didSet { if isEnabled != oldValue { for button in buttons { button.isEnabled = isEnabled } } } }
    private var scale: CGFloat = 1
    private var text = NSColor.labelColor, fill = NSColor.clear
    private var appliedRepaintKey: RepaintKey?
    private var cachedMeasure: (key: MeasureKey, height: CGFloat, frames: [CGRect])?
    private var appliedPlacedKey: MeasureKey?
    var repaintApplyCount = 0
    var measureComputeCount = 0
    var layoutPlaceCount = 0

    nonisolated override var isFlipped: Bool { true }

    func setPrompts(_ prompts: [String]) {
        guard prompts != self.prompts else { return }
        let focused = buttons.firstIndex { window?.firstResponder === $0 }.map { self.prompts[$0] }
        self.prompts = prompts
        for button in buttons { button.removeFromSuperview() }
        buttons = prompts.map { prompt in
            let button = NSButton(title: prompt, target: self, action: #selector(sendPrompt(_:)))
            button.isBordered = false
            button.wantsLayer = true
            button.setAccessibilityLabel(prompt)
            button.isEnabled = isEnabled
            button.cell?.lineBreakMode = .byTruncatingTail
            addSubview(button)
            return button
        }
        appliedRepaintKey = nil
        cachedMeasure = nil
        appliedPlacedKey = nil
        repaint()
        needsLayout = true
        if let focused { FocusRoute(.system, "Home starter prompts listed").moveKeyboard(in: window, to: buttons.first { $0.title == focused } ?? buttons.first) }
    }

    func applyScale(_ value: CGFloat) {
        guard value != scale else { return }
        scale = value
        cachedMeasure = nil
        appliedPlacedKey = nil
        repaint()
        needsLayout = true
    }

    func applyColors(text: NSColor, fill: NSColor) {
        self.text = text
        self.fill = fill
        repaint()
    }

    private func repaint() {
        let cornerRadius = Metrics.buttonCornerRadius
        let key = RepaintKey(
            look: look,
            scale: scale,
            text: ColorKey(text),
            fill: ColorKey(fill),
            cornerRadius: cornerRadius,
            buttonCount: buttons.count
        )
        guard appliedRepaintKey != key else { return }
        appliedRepaintKey = key
        repaintApplyCount += 1
        let font = NSFont.systemFont(ofSize: TypeScale.Base.detail * scale)
        let backgroundColor = look == .plain ? NSColor.clear.cgColor : fill.cgColor
        for button in buttons {
            if button.font != font { button.font = font }
            button.contentTintColor = text
            button.layer?.backgroundColor = backgroundColor
            if button.layer?.cornerRadius != cornerRadius { button.layer?.cornerRadius = cornerRadius }
        }
    }

    /// The same layout measures and places chips, including narrow panes and long translations.
    @discardableResult func measure(width: CGFloat, place: Bool = false) -> CGFloat {
        guard !buttons.isEmpty else { return 0 }
        let key = MeasureKey(width: width, look: look, scale: scale, buttonCount: buttons.count)
        let height: CGFloat
        let frames: [CGRect]
        if let cached = cachedMeasure, cached.key == key {
            height = cached.height
            frames = cached.frames
        } else {
            measureComputeCount += 1
            let gap = 6 * scale, rowHeight = 28 * scale
            var x: CGFloat = 0, y: CGFloat = 0
            var computed: [CGRect] = []
            computed.reserveCapacity(buttons.count)
            for button in buttons {
                let w = look == .stacked ? width : min(width, ceil(button.intrinsicContentSize.width) + 20 * scale)
                if x > 0, x + w > width { x = 0; y += rowHeight + gap }
                computed.append(CGRect(x: x, y: y, width: w, height: rowHeight))
                x += w + gap
            }
            height = y + rowHeight
            frames = computed
            cachedMeasure = (key, height, frames)
        }
        if place, appliedPlacedKey != key {
            appliedPlacedKey = key
            layoutPlaceCount += 1
            for (button, frame) in zip(buttons, frames) where button.frame != frame {
                button.frame = frame
            }
        }
        return height
    }

    override func layout() { super.layout(); measure(width: bounds.width, place: true) }

    @objc private func sendPrompt(_ sender: NSButton) {
        guard isEnabled, !isHiddenOrHasHiddenAncestor, buttons.contains(sender) else { return }
        onSend(sender.title)
    }
}
