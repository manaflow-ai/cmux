public import AppKit

/// One toast drawn in place by the view that decides where it shows (a pane's banner, a page's prompt) instead
/// of the window's toast panel (``CmuxToastCenter``): the shared ``CmuxToastView`` in the toast style the person
/// picked (``CmuxToastStyleStore``, the Toast Playground), drawn again when its toast or the style changes.
/// Every toast and prompt of the app then has one look and one code path (Lawrence, 2026-12-03: "we need to
/// reuse code for all the toasts/confirmation prompt type things").
@MainActor
public final class CmuxToastSlot: NSView, CmuxToastStyleFollowing {
    /// The toast's primary button.
    public var onAction: (() -> Void)?
    /// The toast's second button (``CmuxToast/secondaryAction``).
    public var onSecondaryAction: (() -> Void)?
    /// The close button.
    public var onClose: (() -> Void)?
    /// Runs after each rebuild with the new view (accessibility identifiers of a caller's own).
    public var onBuild: ((CmuxToastView) -> Void)?
    /// The toast it shows; nil shows nothing.
    public var toast: CmuxToast? {
        didSet { if toast != oldValue { rebuild() } }
    }
    /// The view that draws ``toast`` now.
    public private(set) var toastView: CmuxToastView?
    private let styles: CmuxToastStyleStore

    /// - Parameter styles: The picked toast style, followed while the slot lives (the shared center's).
    public init(styles: CmuxToastStyleStore = CmuxToastCenter.shared.styles) {
        self.styles = styles
        super.init(frame: .zero)
        styles.follow(self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The style the slot draws in now.
    public var style: CmuxToastStyle { styles.style }

    public func toastStyleDidChange(_ style: CmuxToastStyle) { rebuild() }

    /// The toast's own size (zero with no toast).
    public override var fittingSize: NSSize { toastView?.fittingSize ?? .zero }

    private func rebuild() {
        toastView?.removeFromSuperview()
        toastView = nil
        guard let toast else { return }
        let view = CmuxToastView(toast: toast, style: styles.style)
        // In the window's own content, not the toast panel's clear window: the glass samples what is under it.
        view.surface?.samplesBehindWindow = false
        view.onAction = { [weak self] in self?.onAction?() }
        view.onSecondaryAction = { [weak self] in self?.onSecondaryAction?() }
        view.onClose = { [weak self] in self?.onClose?() }
        addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: leadingAnchor),
            view.trailingAnchor.constraint(equalTo: trailingAnchor),
            view.topAnchor.constraint(equalTo: topAnchor),
            view.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        toastView = view
        onBuild?(view)
        invalidateIntrinsicContentSize()
        superview?.needsLayout = true
    }
}
