import AppKit
import CmuxNextDesign

/// Holds a ``ServerTextField``'s AppKit field, centered vertically, and gives it the first
/// responder of the window it joins when asked to (once per window).
final class ServerTextFieldBox: NSView {
    let field: ThemedTextField
    struct HeightKey: Equatable {
        let font: NSFont?
        let controlSize: NSControl.ControlSize
        let scale: CGFloat
    }

    private let autofocus: Bool
    private weak var focusedWindow: NSWindow?
    private var cachedHeight: (key: HeightKey, height: CGFloat)?
    var measureFieldHeight: @MainActor (ThemedTextField) -> CGFloat = { $0.intrinsicContentSize.height }

    init(field: ThemedTextField, autofocus: Bool) {
        self.field = field
        self.autofocus = autofocus
        super.init(frame: .zero)
        field.translatesAutoresizingMaskIntoConstraints = false
        addSubview(field)
        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(equalTo: leadingAnchor),
            field.trailingAnchor.constraint(equalTo: trailingAnchor),
            field.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var intrinsicContentSize: NSSize {
        let key = HeightKey(font: field.font, controlSize: field.controlSize, scale: window?.backingScaleFactor ?? 2)
        if let cached = cachedHeight, cached.key == key {
            return NSSize(width: NSView.noIntrinsicMetric, height: cached.height)
        }
        let height = measureFieldHeight(field)
        cachedHeight = (key, height)
        return NSSize(width: NSView.noIntrinsicMetric, height: height)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        cachedHeight = nil
        invalidateIntrinsicContentSize()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard autofocus, let window, focusedWindow !== window else { return }
        focusedWindow = window
        window.makeFirstResponder(field)
    }
}
