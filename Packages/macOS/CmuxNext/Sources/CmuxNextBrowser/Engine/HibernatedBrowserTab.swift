public import CmuxNextCompat
public import AppKit; public import CmuxNextWakeups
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
    public let pageChromeARGB: UInt32?
    @ObservationIgnored public let siteChromeColors: SiteChromeColors?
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
    @ObservationIgnored var snapshotImageWrapCount: Int { snapshotView.imageWrapCount }
    @ObservationIgnored var snapshotLayoutApplyCount: Int { snapshotView.layoutApplyCount }

    public init(id: BrowserTabID, engine: BrowserEngineKind, profile: BrowserProfileID, state: BrowserTabState,
                favicon: NSImage?, restoreState: BrowserRestoreState, snapshotPointSize: CGSize? = nil,
                pageChromeARGB: UInt32? = nil, siteChrome: SiteChromeColors? = nil,
                snapshot: @escaping @MainActor () -> CGImage?) {
        self.id = id
        self.engineKind = engine
        self.profileID = profile
        self.pageChromeARGB = pageChromeARGB
        self.siteChromeColors = siteChrome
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
        snapshotView = HibernatedSnapshotView(capturePointSize: snapshotPointSize, source: snapshot)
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
    private let capturePointSize: CGSize?
    private let source: @MainActor () -> CGImage?
    private var attachedToWindow = false
    private var displayedCGImage: CGImage?
    private var appliedImageFrame: NSRect?
    var imageWrapCount = 0
    var layoutApplyCount = 0

    init(capturePointSize: CGSize?, source: @escaping @MainActor () -> CGImage?) {
        self.capturePointSize = capturePointSize.flatMap { $0.width > 0 && $0.height > 0 ? $0 : nil }
        self.source = source
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = true
        imageView.imageScaling = .scaleProportionallyUpOrDown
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
        layoutImageView()
    }

    private func layoutImageView() {
        let nextFrame: NSRect
        if let pointSize = capturePointSize {
            // Pin the captured logical viewport size to top-left and clip overflow via `self.clipsToBounds`
            // so downscaled `leavePicture` thumbnails fill the viewport while pane resizes never stretch them.
            let y = isFlipped ? 0 : bounds.height - pointSize.height
            nextFrame = NSRect(x: 0, y: y, width: pointSize.width, height: pointSize.height)
        } else {
            nextFrame = bounds
        }
        guard appliedImageFrame != nextFrame else { return }
        appliedImageFrame = nextFrame
        layoutApplyCount += 1
        if imageView.frame != nextFrame { imageView.frame = nextFrame }
    }

    func refresh() {
        guard !isHiddenOrHasHiddenAncestor, let image = source() else {
            clear()
            return
        }
        layoutImageView()
        if displayedCGImage !== image || imageView.image == nil {
            displayedCGImage = image
            imageWrapCount += 1
            imageView.image = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
        }
        if imageView.isHidden { imageView.isHidden = false }
    }

    func clear() {
        guard displayedCGImage != nil || imageView.image != nil || !imageView.isHidden else { return }
        displayedCGImage = nil
        if imageView.image != nil { imageView.image = nil }
        if !imageView.isHidden { imageView.isHidden = true }
    }
}

extension HibernatedBrowserTab {
    public func fetchFavicon(_ url: URL) async -> NSImage? { await BrowserFaviconLoader.shared.favicon(at: url, profile: profileID) }
}
