public import AppKit
import CmuxNextWakeups

/// An update hand-off's new copy draws each browser pane before its page can (RFD 0082; docs/design/launch-shell-first.md:
/// the shell and every pane show at once, content follows): Chromium starts only after the old copy quits, so until the
/// page's first frame the pane shows the old copy's last picture of it, never an empty page area. A picture only: clicks
/// and the pointer reach the page under it. Each display frame it stays on top of the page area and goes at the page's
/// first frame or when the area changes size; a backstop takes it down if the page never paints.
@MainActor
public final class BrowserHandoffStill: NSView {
    let image: CGImage
    private weak var chrome: BrowserChromeView?
    private var frames: FrameClient?
    private let limit = DemandTimer(owner: "browser.handoff-still")
    /// Runs when the backstop took the still down before the page painted (``show(_:in:limit:onBackstop:)``).
    private var onBackstop: (@MainActor () -> Void)?

    /// Launch-mark names of the still's events (`UpdateHandoffArrival.onLaunchMark`): no saved picture of the page,
    /// a picture of another size or scale than the page area, and the backstop taking it down before the page painted.
    public static let noStillMark = "handoff.no_still"
    public static let mismatchMark = "handoff.still_mismatch"
    public static let backstopMark = "handoff.still_backstop"

    private init(image: CGImage, chrome: BrowserChromeView) {
        self.image = image
        self.chrome = chrome
        super.init(frame: chrome.contentContainer.bounds)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override public func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// The page drew a frame: a Chromium page painted its document; a page not yet started did not; any other engine has.
    public static func pagePainted(_ chrome: BrowserChromeView) -> Bool {
        if let cef = chrome.tab as? CEFTab { return cef.documentPainted }
        return !(chrome.tab is DeferredBrowserTab)
    }

    /// The still `chrome` shows now.
    public static func shown(in chrome: BrowserChromeView) -> BrowserHandoffStill? {
        chrome.contentContainer.subviews.lazy.compactMap { $0 as? BrowserHandoffStill }.first
    }

    /// An update hand-off draws this pane: asks `pictures` once for the page's last picture (the old copy saved it before it
    /// opened this copy) and shows it until the page paints. `asked`, its owner's, holds the pages asked for already; `log`
    /// names a missing or mismatched picture and a backstop, `mark` records each as a launch mark. True while one shows.
    package static func draws(in chrome: BrowserChromeView, key: String, pictures: BrowserPageFrames?, name: String,
                              asked: inout Set<String>, mark: @escaping @MainActor (String) -> Void = { _ in },
                              log: @escaping @MainActor (String) -> Void) -> Bool {
        if shown(in: chrome) != nil { return true }
        guard !pagePainted(chrome), asked.insert(key).inserted else { return false }
        Task { [weak chrome] in
            guard let image = await pictures?.lastPicture(key) else { mark(noStillMark); return log("no still for \(name)") }
            guard let chrome else { return }
            if let mismatch = mismatch(image, in: chrome) { mark(mismatchMark); return log("still size mismatch \(name) \(mismatch)") }
            show(image, in: chrome) { mark(backstopMark); log("still backstop \(name): the page did not paint in time") }
        }
        return false
    }

    /// Shows `image` over `chrome`'s page area until the page paints, at most `limit` (then `onBackstop` runs). False when the
    /// page painted already or the picture is not the area's size: a picture of another size would show the page scaled or
    /// cut (cmux#57419).
    @discardableResult
    public static func show(_ image: CGImage, in chrome: BrowserChromeView, limit: Duration = .seconds(15),
                            onBackstop: (@MainActor () -> Void)? = nil) -> Bool {
        guard shown(in: chrome) == nil, !pagePainted(chrome), mismatch(image, in: chrome) == nil else { return false }
        let still = BrowserHandoffStill(image: image, chrome: chrome)
        still.autoresizingMask = [.width, .height]
        still.wantsLayer = true
        still.layer?.contents = image
        still.layer?.contentsGravity = .resize
        still.layer?.contentsScale = chrome.resolvedBackingScale
        chrome.contentContainer.addSubview(still, positioned: .above, relativeTo: nil)
        let frames = FrameClient(owner: "browser.handoff-still", isAnimation: false, on: .app) { [weak still] _ in still?.follow() ?? false }
        still.frames = frames
        frames.activate()
        still.onBackstop = onBackstop
        still.limit.schedule(after: limit, reason: "handoff still backstop") { @MainActor [weak still] in
            guard let still else { return }
            still.onBackstop?()
            still.clear()
        }
        return true
    }

    /// Why `image` cannot stand in for `chrome`'s page: its size and the page area's, `still=WxHpx pane=WxH@S` (nil when it
    /// fits within 2 pt).
    public static func mismatch(_ image: CGImage, in chrome: BrowserChromeView) -> String? {
        let area = chrome.contentContainer.bounds.size, scale = chrome.resolvedBackingScale
        guard !fits(image, in: area, scale: scale) else { return nil }
        return "still=\(image.width)x\(image.height)px pane=\(Int(area.width))x\(Int(area.height))@\(Int(scale))"
    }

    /// The still within 2 pt of the page area's size (`scale` pixels a point).
    nonisolated static func fits(_ image: CGImage, in area: CGSize, scale: CGFloat) -> Bool {
        guard scale > 0, area.width >= 1, area.height >= 1 else { return false }
        return abs(CGFloat(image.width) / scale - area.width) <= 2 && abs(CGFloat(image.height) / scale - area.height) <= 2
    }

    /// One display frame: the still goes once the page painted or the area changed size, else stays on top of the page area
    /// (a page that came in under it). False ends the frames.
    private func follow() -> Bool {
        guard let chrome, let area = superview else { clear(); return false }
        if Self.pagePainted(chrome) || Self.mismatch(image, in: chrome) != nil { clear(); return false }
        if area.subviews.last !== self { area.addSubview(self, positioned: .above, relativeTo: nil) }
        return true
    }

    private func clear() {
        frames?.deactivate()
        frames = nil
        limit.cancel()
        removeFromSuperview()
    }
}
