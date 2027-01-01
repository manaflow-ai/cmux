import AppKit
import CmuxNextCompat
import CmuxNextDesign

/// Renders one mounted contribution's scene in AppKit: the custom sidebar section a JS app (the
/// customize app's `cmux.section/1`) describes as a tree of kit nodes, drawn with the sidebar's own
/// row tokens and theme so it reads as a built-in section (no SwiftUI, no web view).
///
/// The script's scene arrives as op batches (`apps-scene`) that the model applies; this view keeps one
/// ``AppSceneNodeNSView`` per node id and, on each change, reconfigures the views whose node changed,
/// makes views for new nodes and drops the views of removed ones. A change is noticed by Observation
/// (no polling) while the view is in a window, and any layout pass draws a pending one; ``onContentSizeChange`` tells the host when the
/// height may have changed. Loading draws nothing; a failed or disconnected mount draws one quiet row
/// (``AppFailureNSView``): what happened in plain words, with the raw reason under Details. Every node type of the kit has an AppKit view here, so no scene falls back to
/// SwiftUI. A kept view whose app's last save did not load draws ``AppSceneReloadMarkerView`` under it.
final class AppSceneNativeView: NSView {
    private struct HeightKey: Equatable {
        let revision: Int
        let status: AppSceneModel.Status
        let reloadFailure: String?
        let width: CGFloat
        let rootID: ObjectIdentifier?
    }

    private struct LayoutKey: Equatable {
        let revision: Int
        let status: AppSceneModel.Status
        let reloadFailure: String?
        let fillsBounds: Bool
        let boundsSize: NSSize
        let rootID: ObjectIdentifier?
    }

    let model: AppSceneModel
    /// The app bundle's folder: `Image` nodes read their `src` from it.
    let bundleDirectory: URL?
    /// Runs after a redraw that may have changed ``preferredHeight(width:)``.
    var onContentSizeChange: (() -> Void)?
    /// The root takes the view's whole bounds (a widget tile), not its own height.
    var fillsBounds = false {
        didSet {
            if fillsBounds != oldValue {
                appliedLayoutKey = nil
                needsLayout = true
            }
        }
    }
    private var views: [String: AppSceneNodeNSView] = [:]
    private var rootView: AppSceneNodeNSView?
    /// The failed or disconnected mount's row (plain words, Copy Error, Details).
    private let failure: AppFailureNSView
    /// Under a kept view whose app's last save did not load.
    private let reloadMarker = AppSceneReloadMarkerView()
    /// The clock this scene's host-ticking Texts (`date`) tick on: one deadline per second for the mount.
    let clock = AppSceneClock()
    private var drawnRevision = -1
    private var drawnStatus: AppSceneModel.Status?
    private var drawnReloadFailure: String?
    /// Whether this scene has drawn its first frame: a node the first scene draws does not play its
    /// `transition` in (ABI.md Props, as the web renderer); one a later render adds does.
    private var drewScene = false
    private var cachedHeight: (key: HeightKey, height: CGFloat)?
    private var appliedLayoutKey: LayoutKey?
    var preferredHeightComputeCount = 0
    var layoutApplyCount = 0

    /// - Parameter copyText: What the failure row's Copy Error does with the raw reason (the general
    ///   pasteboard); tests pass a recorder.
    init(model: AppSceneModel, bundleDirectory: URL? = nil,
         copyText: @escaping @MainActor (String) -> Void = AppFailureNSView.copyToPasteboard) {
        self.model = model
        self.bundleDirectory = bundleDirectory
        failure = AppFailureNSView(copyText: copyText)
        super.init(frame: .zero)
        wantsLayer = true
        failure.isHidden = true
        failure.onSizeChange = { [weak self] in
            self?.cachedHeight = nil
            self?.appliedLayoutKey = nil
            self?.needsLayout = true
            self?.invalidateIntrinsicContentSize()
            self?.onContentSizeChange?()
        }
        failure.onReload = { [model] in model.reload() }
        addSubview(failure)
        reloadMarker.isHidden = true
        addSubview(reloadMarker)
        needsLayout = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    nonisolated override var isFlipped: Bool { true }

    /// What a redraw depends on: the applied batch count and the status.
    private struct Pass: Equatable, Sendable {
        let revision: Int
        let status: AppSceneModel.Status
        let reloadFailure: String?
    }

    /// The task that redraws on each scene change while the view is in a window.
    private var feed: Task<Void, Never>?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        feed?.cancel()
        feed = nil
        guard window != nil else { return }
        // task-owner: this view (cancelled when it leaves its window); event-driven (Observation), one
        // wake per change burst, after the main-actor transaction that applied the ops.
        feed = Task { [weak self, model] in
            for await _ in ObservationStream({ () -> Pass in
                _ = model.scene // tracked: every applied batch replaces the scene's nodes
                return Pass(revision: model.revision, status: model.status, reloadFailure: model.reloadFailure)
            }) {
                self?.redrawIfNeeded()
            }
        }
    }

    /// Redraws when the model changed since the last draw; reports a size change.
    func redrawIfNeeded() {
        guard model.revision != drawnRevision || model.status != drawnStatus || model.reloadFailure != drawnReloadFailure else { return }
        let markerChanged = model.reloadFailure != drawnReloadFailure
        drawnRevision = model.revision
        drawnStatus = model.status
        drawnReloadFailure = model.reloadFailure
        cachedHeight = nil
        appliedLayoutKey = nil
        let before = rootView.map { $0.height(width: bounds.width) }
        // A host sized to the scene's width (a titlebar status item) hears a width change too.
        let widthBefore = rootView?.naturalWidth
        reconcile()
        needsLayout = true
        invalidateIntrinsicContentSize()
        if before != rootView.map({ $0.height(width: bounds.width) }) || widthBefore != rootView?.naturalWidth || !failure.isHidden || markerChanged {
            onContentSizeChange?()
        }
    }

    private func reconcile() {
        switch model.status {
        case .failed(let reason):
            reloadMarker.isHidden = true
            return showFailure { $0.show(failure: AppFailureCopy(reason: reason)) }
        case .disconnected(let reason):
            reloadMarker.isHidden = true
            return showFailure { $0.show(disconnected: reason) }
        case .loading, .ready:
            if !failure.isHidden { failure.isHidden = true }
        }
        if let reason = model.reloadFailure, model.status == .ready {
            reloadMarker.show(reason)
            if reloadMarker.isHidden { reloadMarker.isHidden = false }
        } else {
            if !reloadMarker.isHidden { reloadMarker.isHidden = true }
        }
        var live = Set<String>()
        live.reserveCapacity(views.count)
        let next = model.scene.root.flatMap { view(for: $0, live: &live) }
        if live.count != views.count { views = views.filter { live.contains($0.key) } }
        if next !== rootView {
            rootView?.removeFromSuperview()
            if let next { addSubview(next) }
            rootView = next
        }
        if rootView != nil { drewScene = true }
    }

    /// Draws the failure row in place of the scene.
    private func showFailure(_ configure: (AppFailureNSView) -> Void) {
        configure(failure)
        failure.isHidden = false
        rootView?.removeFromSuperview()
        rootView = nil
        views.removeAll()
        // The scene that comes back draws fresh: its first frame does not animate in.
        drewScene = false
    }

    /// The view of node `id`, reused when the node keeps its type, configured with its current value,
    /// and given its children's views.
    private func view(for id: String, live: inout Set<String>) -> AppSceneNodeNSView? {
        guard let node = model.scene[id], live.insert(id).inserted else { return nil }
        let view: AppSceneNodeNSView
        if let existing = views[id], existing.node.type == node.type {
            view = existing
            if existing.node != node { existing.configure(node) }
        } else {
            view = Self.make(id: id, node: node)
            view.model = model
            view.bundleDirectory = bundleDirectory
            view.configure(node)
            if !drewScene { view.enterPending = false }
            views[id] = view
        }
        if Self.isContainer(node.type) {
            view.setChildren(model.scene.flattenedChildren(of: id).compactMap { self.view(for: $0, live: &live) })
        }
        return view
    }

    private static func isContainer(_ type: AppSceneNodeType) -> Bool {
        switch type {
        case .vStack, .lazyVStack, .group, .forEach, .reorderable, .hStack, .zStack, .panel, .button: true
        default: false
        }
    }

    private static func make(id: String, node: AppSceneNode) -> AppSceneNodeNSView {
        switch node.type {
        case .row: AppSceneRowNSView(id: id, node: node)
        case .text: AppSceneTextNSView(id: id, node: node)
        case .icon: AppSceneIconNSView(id: id, node: node)
        case .image: AppSceneImageNSView(id: id, node: node)
        case .badge: AppSceneBadgeNSView(id: id, node: node)
        case .emptyState: AppSceneEmptyStateNSView(id: id, node: node)
        case .divider: AppSceneDividerNSView(id: id, node: node)
        case .spacer: AppSceneSpacerNSView(id: id, node: node)
        case .button: AppSceneButtonNSView(id: id, node: node)
        case .menu: AppSceneMenuNSView(id: id, node: node)
        case .panel: AppScenePanelNSView(id: id, node: node)
        case .toggle: AppSceneToggleNSView(id: id, node: node)
        case .slider: AppSceneSliderNSView(id: id, node: node)
        case .textField: AppSceneTextFieldNSView(id: id, node: node)
        case .progressView: AppSceneProgressNSView(id: id, node: node)
        case .circle, .capsule, .rectangle, .roundedRectangle, .line: AppSceneShapeNSView(id: id, node: node)
        case .zStack: AppSceneZStackNSView(id: id, node: node)
        case .particles: AppSceneParticlesNSView(id: id, node: node)
        case .reorderable: AppSceneReorderableNSView(id: id, node: node)
        case .vStack, .lazyVStack, .group, .forEach, .hStack: AppSceneStackNSView(id: id, node: node)
        }
    }

    /// The root's own scale, rotation and offset count too: a click hits it where it is drawn.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point), let rootView, !rootView.isHidden else { return super.hitTest(point) }
        if let drawn = rootView.hitDrawn(convert(point, from: superview), in: self) { return drawn }
        return hit.isDescendant(of: rootView) ? self : hit
    }

    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != frame.size
        super.setFrameSize(newSize)
        if changed { needsLayout = true }
    }

    /// The scene's height laid out `width` points wide.
    func preferredHeight(width: CGFloat) -> CGFloat {
        redrawIfNeeded()
        let key = HeightKey(
            revision: model.revision,
            status: model.status,
            reloadFailure: model.reloadFailure,
            width: width,
            rootID: rootView.map(ObjectIdentifier.init)
        )
        if let cached = cachedHeight, cached.key == key { return cached.height }
        preferredHeightComputeCount += 1
        let height: CGFloat
        if !failure.isHidden {
            height = ceil(failure.height(width: width))
        } else {
            let marker = reloadMarker.isHidden ? 0 : reloadMarker.height
            height = ceil(rootView?.height(width: width) ?? 0) + marker
        }
        cachedHeight = (key, height)
        return height
    }

    /// The scene's natural width (a status item's row), nil before a scene draws, while it shows a
    /// failure, or when it fills whatever width it gets.
    var preferredWidth: CGFloat? {
        redrawIfNeeded()
        guard failure.isHidden else { return nil }
        return rootView?.naturalWidth.map { ceil($0) }
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: preferredHeight(width: bounds.width))
    }

    private func place(_ view: NSView, _ rect: CGRect) { if view.frame != rect { view.frame = rect } }

    override func layout() {
        redrawIfNeeded()
        super.layout()
        let key = LayoutKey(
            revision: model.revision,
            status: model.status,
            reloadFailure: model.reloadFailure,
            fillsBounds: fillsBounds,
            boundsSize: bounds.size,
            rootID: rootView.map(ObjectIdentifier.init)
        )
        guard appliedLayoutKey != key else { return }
        appliedLayoutKey = key
        layoutApplyCount += 1

        if !failure.isHidden {
            place(failure, CGRect(x: 0, y: 0, width: bounds.width, height: ceil(failure.height(width: bounds.width))))
        }
        guard let rootView else { return }
        if fillsBounds {
            place(rootView, bounds)
        } else {
            let width = min(rootView.naturalWidth ?? bounds.width, bounds.width)
            place(rootView, CGRect(x: 0, y: 0, width: width, height: rootView.height(width: width)))
        }
        if !reloadMarker.isHidden {
            place(reloadMarker, CGRect(x: 0, y: rootView.frame.maxY, width: bounds.width, height: reloadMarker.height))
        }
    }

}
