public import AppKit

/// The AppKit host of one mounted scene (a sidebar section, a Session Info section, an app pane): an
/// `NSView` plus a height for a width. The scene draws in AppKit (``AppSceneNativeView``, with the
/// sidebar's own row tokens and the theme), whatever nodes it uses.
public final class AppSceneHostingView: NSView {
    private struct HeightKey: Equatable {
        let width: CGFloat
        let fillsBounds: Bool
        let revision: Int
        let status: AppSceneModel.Status
        let reloadFailure: String?
    }

    public let model: AppSceneModel
    /// Runs when the content's height may have changed (a new scene, a status change).
    public var onContentSizeChange: (() -> Void)?
    /// The scene's root fills the host's bounds (a widget tile has a fixed size; its frame's spacers
    /// take the room left) instead of taking its own height (a sidebar section).
    public var fillsBounds: Bool {
        get { native.fillsBounds }
        set {
            guard native.fillsBounds != newValue else { return }
            native.fillsBounds = newValue
            cachedHeight = nil
        }
    }
    private let native: AppSceneNativeView
    private var cachedHeight: (key: HeightKey, height: CGFloat)?
    var onMeasureHeight: (@MainActor () -> Void)?
    var onLayoutNative: (@MainActor () -> Void)?

    /// - Parameters:
    ///   - model: The mount's scene.
    ///   - bundleDirectory: The app bundle's folder, where `Image` nodes read their files.
    public init(model: AppSceneModel, bundleDirectory: URL?) {
        self.model = model
        native = AppSceneNativeView(model: model, bundleDirectory: bundleDirectory)
        super.init(frame: .zero)
        native.onContentSizeChange = { [weak self] in
            self?.cachedHeight = nil
            self?.invalidateIntrinsicContentSize()
            self?.onContentSizeChange?()
        }
        native.autoresizingMask = [.width, .height]
        addSubview(native)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    public nonisolated override var isFlipped: Bool { true }

    /// Brings a scene change applied in this main-actor turn onto the screen now (a host that lays
    /// out right after applying ops, before the observation's next turn).
    public override func layoutSubtreeIfNeeded() {
        cachedHeight = nil
        native.redrawIfNeeded()
        super.layoutSubtreeIfNeeded()
    }

    public override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: preferredHeight(width: bounds.width))
    }

    /// The scene's height when laid out `width` points wide.
    public func preferredHeight(width: CGFloat) -> CGFloat {
        let key = HeightKey(
            width: width,
            fillsBounds: fillsBounds,
            revision: model.revision,
            status: model.status,
            reloadFailure: model.reloadFailure
        )
        if let cachedHeight, cachedHeight.key == key { return cachedHeight.height }
        let height = native.preferredHeight(width: width)
        cachedHeight = (key, height)
        onMeasureHeight?()
        return height
    }

    /// The scene's natural width, nil before it draws, while it shows a failure, or when it fills
    /// the width it gets (a titlebar status item sizes to it).
    public var preferredWidth: CGFloat? { native.preferredWidth }

    public override func layout() {
        super.layout()
        if native.frame != bounds {
            native.frame = bounds
            onLayoutNative?()
        }
    }
}
