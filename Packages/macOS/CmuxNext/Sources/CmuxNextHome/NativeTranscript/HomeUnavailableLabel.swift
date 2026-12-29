public import AppKit
public import CmuxNextDesign

/// Why Home is unavailable (an owner too old for this app, a migration notice): one centred reason in the middle of the
/// pane, hidden while Home is available. A long reason wraps in a narrow pane instead of clipping.
public final class HomeUnavailableLabel: ChromeLabel {
    private struct MeasureKey: Equatable {
        let width: CGFloat
        let text: String
        let font: NSFont?
    }

    /// How many times ``place(in:)`` measured the text (HomeResizeChromeWasteTests).
    public private(set) var measures = 0
    private var cachedHeight: (key: MeasureKey, height: CGFloat)?

    /// The label, hidden until the owner answers: a daemon still connecting is not one too old.
    public static func make(_ text: String) -> HomeUnavailableLabel {
        let label = HomeUnavailableLabel(labelWithString: "")
        label.alignment = .center
        label.maximumNumberOfLines = 0
        label.lineBreakMode = .byWordWrapping
        label.wraps = true
        label.stringValue = text
        label.isHidden = true
        return label
    }

    /// Centres the reason in `bounds`, 24 pt in from each side. Hidden, it is not measured or marked for display: a pane
    /// width change lays Home out once a frame, and its owner asks for a layout when it shows the reason.
    public func place(in bounds: NSRect) { // perf-hot: 1ms motion-frame (each frame of a pane width change of the Home)
        guard !isHidden else { return }
        let inset: CGFloat = 24
        let width = max(0, bounds.width - 2 * inset)
        if preferredMaxLayoutWidth != width { preferredMaxLayoutWidth = width }
        let key = MeasureKey(width: width, text: stringValue, font: font)
        let height: CGFloat
        if let cachedHeight, cachedHeight.key == key {
            height = cachedHeight.height
        } else {
            measures += 1
            height = ceil(size(forWidth: width).height)
            cachedHeight = (key, height)
        }
        let nextFrame = NSRect(x: inset, y: (bounds.height - height) / 2, width: width, height: height)
        if frame != nextFrame { frame = nextFrame }
    }
}
