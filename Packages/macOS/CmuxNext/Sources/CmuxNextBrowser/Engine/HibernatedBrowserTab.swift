public import AppKit
public import Foundation
public import Observation

/// Stands in for a page that hibernated (its engine page was closed to
/// free memory): keeps the URL, title and favicon until the App restores the
/// real page. Navigating or reloading asks the host (`onWake`) to restore it first.
///
/// Displays the saved tab snapshot in-pane inside `contentView` when available while async restore/reload runs,
/// instead of flashing a blank pane. When no snapshot is cached, `contentView` stays empty so the pane background shows.
@Observable
public final class HibernatedBrowserTab: BrowserTab {
    public let id: BrowserTabID
    public let engineKind: BrowserEngineKind
    public let profileID: BrowserProfileID
    public let presentation: BrowserPresentation = .inView
    public private(set) var state: BrowserTabState
    public let favicon: NSImage?
    public let pendingPrompts: [BrowserPrompt] = []
    @ObservationIgnored public weak var delegate: (any BrowserTabDelegate)?
    @ObservationIgnored public weak var keyRouter: (any BrowserKeyRouting)?
    /// The saved history the real page is recreated with.
    public let restoreState: BrowserRestoreState
    /// The last page pixels (previews, `snapshot()`); nil once the host's cache let them go.
    public var snapshotImage: CGImage? { snapshotSource() }
    private let snapshotSource: @MainActor () -> CGImage?
    /// What woke the page, for the host to apply once it is restored.
    public enum Wake: Sendable, Hashable {
        case load(URL)
        case reload
        case goBack
        case goForward
    }

    /// Called when the user asks for the page (reload, navigate, history):
    /// the host restores it, then applies the request.
    @ObservationIgnored public var onWake: ((Wake) -> Void)?
    @ObservationIgnored private let snapshotView: HibernatedSnapshotView
    @ObservationIgnored public var contentView: NSView { snapshotView }

    public init(id: BrowserTabID, engine: BrowserEngineKind, profile: BrowserProfileID, state: BrowserTabState,
                favicon: NSImage?, restoreState: BrowserRestoreState, snapshot: @escaping @MainActor () -> CGImage?) {
        self.id = id
        self.engineKind = engine
        self.profileID = profile
        var saved = BrowserTabState(url: state.url, title: state.title)
        saved.canGoBack = state.canGoBack
        saved.canGoForward = state.canGoForward
        saved.zoom = state.zoom
        // The omnibar's lock and the page's icon while it sleeps and wakes, as before it slept.
        saved.security = state.security
        saved.faviconURL = state.faviconURL
        // A muted tab stays muted asleep (the strip's speaker) and wakes muted.
        saved.isAudioMuted = state.isAudioMuted
        self.state = saved
        self.favicon = favicon
        self.restoreState = restoreState
        self.snapshotSource = snapshot
        snapshotView = HibernatedSnapshotView(source: snapshot)
    }

    public func load(_ url: URL) { onWake?(.load(url)) }
    public func reload() { onWake?(.reload) }
    public func goBack() { onWake?(.goBack) }
    public func goForward() { onWake?(.goForward) }
    public func stop() {}
    public func setFocused(_ focused: Bool) {}
    public func setContentVisible(_ visible: Bool) {
        if visible { snapshotView.refresh() } else { snapshotView.clear() }
    }
    public func snapshot() async throws -> CGImage {
        guard let snapshotImage else { throw BrowserTabError.snapshotUnavailable }
        return snapshotImage
    }
    public func evaluate(_ script: String, world: BrowserScriptWorld, gesture: BrowserScriptGesture) async throws -> BrowserJSValue {
        throw BrowserTabError.closed
    }
    public func find(_ text: String, direction: BrowserFindDirection, caseSensitive: Bool) async -> BrowserFindResult { .none }
    public func clearFind() {}
    public func setZoom(_ zoom: Double) {}
    public func exitContentFullscreen() {}
    public func showDevTools() {}
    public func close() {
        snapshotView.clear()
    }
}

/// Lightweight snapshot host shown in-pane for a hibernated browser tab while async restore runs.
/// Reads the snapshot lazily when entering a window or revealed (`BrowserHibernation.release` inserts into the
/// snapshot store right after constructing `HibernatedBrowserTab`), and drops the displayed image when hidden.
@MainActor
private final class HibernatedSnapshotView: NSView {
    private let imageView = NSImageView()
    private let source: @MainActor () -> CGImage?
    private var attachedToWindow = false

    init(source: @escaping @MainActor () -> CGImage?) {
        self.source = source
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = true
        imageView.autoresizingMask = [.width, .height]
        imageView.imageScaling = .scaleNone
        imageView.imageAlignment = .alignTopLeft
        imageView.clipsToBounds = true
        imageView.isHidden = true
        addSubview(imageView)
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            attachedToWindow = true
            if !isHiddenOrHasHiddenAncestor { refresh() } else { clear() }
        } else if attachedToWindow {
            clear()
        }
    }

    override func viewDidHide() {
        super.viewDidHide()
        clear()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        if !isHiddenOrHasHiddenAncestor, window != nil || !attachedToWindow {
            refresh()
        }
    }

    override func layout() {
        super.layout()
        imageView.frame = bounds
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        if !isHiddenOrHasHiddenAncestor, window != nil { refresh() }
    }

    func refresh() {
        guard !isHiddenOrHasHiddenAncestor, let image = source() else {
            clear()
            return
        }
        let scale = max(window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2, 1)
        imageView.frame = bounds
        imageView.image = NSImage(cgImage: image, size: NSSize(width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale))
        imageView.isHidden = false
    }

    func clear() {
        imageView.image = nil
        imageView.isHidden = true
    }
}
