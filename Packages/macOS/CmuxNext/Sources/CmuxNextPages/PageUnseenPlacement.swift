public import AppKit
import CmuxNextWakeups

/// Where a page tab's page lies in its view: across it, or the same size outside the window while its pane's paint
/// hold has it drawn unseen, or while it stands in for a tab that came back (``standIn(over:top:clock:)``).
///
/// A pane that switches to a page that has not painted keeps the tab before it until the page's first frame (the
/// paint hold makes the incoming view clear). A Chromium page draws in a window of its own, which a clear ancestor
/// does not hide, so in place it was told hidden, and a hidden Chromium page draws no frame: the frame the hold waited
/// for could not come, and the tab before it stayed for the hold's whole limit, 500 ms, whatever the page took. For
/// the hold the page lies outside the window, at its size, told visible; the hold's end puts it back in the
/// transaction that shows it. A WebKit page draws under a clear view as it is, and stays in place.
@MainActor
public final class PageUnseenPlacement {
    /// How far outside the window the page lies (as a held chat page).
    public static let offset: CGFloat = -100_000
    /// The page lies outside the window for a hold.
    public private(set) var isUnseen = false
    private let sides: [NSLayoutConstraint]
    private weak var content: NSView?
    private weak var host: NSView?

    /// Places `content` across `host`: its leading and trailing edges on the host's.
    public init(_ content: NSView, in host: NSView) {
        self.content = content
        self.host = host
        sides = [content.leadingAnchor.constraint(equalTo: host.leadingAnchor), content.trailingAnchor.constraint(equalTo: host.trailingAnchor)]
        NSLayoutConstraint.activate(sides)
    }

    /// A hold made the host clear until its page painted. True when the page now draws out of sight: a Chromium page
    /// not there already, or a page whose Chromium page is still being made. A tab shown in the turn it was opened or
    /// reopened has none yet when its pane's hold asks: asked only of a page that existed, it stayed in place, the
    /// Chromium page arrived under the clear view and was told hidden, and the tab before it stayed for the hold's
    /// whole limit (journal of a bench twin, 2026-12-08, a Markdown tab reopened: `unseen=0`, an end at the limit with
    /// `painted=0`, its first frame a few refreshes later; once its page existed: `unseen=1`, an end the next refresh).
    public func drawUnseen() -> Bool {
        guard !isUnseen, (content as? PageWebView)?.isOnChromium == true else { return false }
        place(unseen: true)
        return true
    }

    /// The host lays out (a page's change of engine asks for it): a page out of sight whose Chromium page could not
    /// be made shows in WebKit, which draws under a clear view where it is, so it is back across its host now. The
    /// hold that asked finds it in place when it ends.
    public func layOutByEngine() {
        guard isUnseen, (content as? PageWebView)?.isOnChromium != true else { return }
        isUnseen = false
        for side in sides { side.constant = 0 }
        (content as? PageWebView)?.drawsWhileAway = false
    }

    /// The hold ended: the page is back across its host, in the caller's transaction.
    public func endUnseen() {
        guard isUnseen else { return }
        place(unseen: false)
    }

    private func place(unseen: Bool) {
        isUnseen = unseen
        for side in sides { side.constant = unseen ? Self.offset : 0 }
        host?.layoutSubtreeIfNeeded()
        // Out of sight it keeps drawing until the hold ends, not only until its first frame (`PageWebView.drawsAway`);
        // set once it lies there, so the page is told where it is now.
        (content as? PageWebView)?.drawsWhileAway = unseen
        (content as? PageWebView)?.chromiumWindowMoved()
    }

    // MARK: A tab that came back

    /// The longest a page stands over a picture of itself: as long as a page back from waiting drawn does.
    public static let pictureLimit: Duration = .seconds(3)
    /// The longest a page with no picture stays out of sight over its host's ground: a paint hold's limit.
    public static let groundLimit: Duration = .milliseconds(500)

    /// The host shows now while its page, made anew, draws out of sight until its first frame
    /// (``standIn(over:top:clock:)``): a paint hold has nothing to wait for.
    public private(set) var standsIn = false
    /// The kept picture the page stands over, in the host.
    public private(set) var picture: NSView?
    private var standInLimit: DemandTimer?

    /// A closed tab comes back on a page made anew (Reopen Closed Tab). Its host shows in the key's turn with what is
    /// true of the tab: the host's own bar (a Markdown tab's address row) over `picture`, the page's last frame kept
    /// as the tab closed (``ClosedPagePictures``), or over the host's ground when none was kept. The page draws out of
    /// sight until its first frame, then takes its place, and the picture goes once the page drew there: a frame of
    /// the page over its picture, never one of neither. A page that painted has nothing to stand in for.
    ///
    /// Before, the host waited clear for that frame under its pane's paint hold, and the pane kept the tab before it,
    /// address row included: 6 to 9 refreshes of another tab's address row and page under a strip that selected the
    /// reopened tab, then an empty page (films of a bench build, 2026-12-08).
    /// - Parameters:
    ///   - picture: the kept picture, at its size in points; nil when none was kept.
    ///   - top: how far under the page view's top the picture's pixels start (``ClosedPagePictures/Picture/top``).
    ///   - clock: times the limit; a test gives its own.
    public func standIn(over picture: NSImage?, top: CGFloat = 0, clock: any Clock<Duration> = ContinuousClock()) {
        guard !standsIn, let page = content as? PageWebView, let host, !page.hasPainted else { return }
        standsIn = true
        if let picture {
            let view = PageStandInPicture(picture)
            host.addSubview(view, positioned: .above, relativeTo: page)
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: host.leadingAnchor),
                view.topAnchor.constraint(equalTo: page.topAnchor, constant: top),
                view.widthAnchor.constraint(equalToConstant: picture.size.width),
                view.heightAnchor.constraint(equalToConstant: picture.size.height),
            ])
            self.picture = view
        }
        _ = drawUnseen()
        let limit = DemandTimer(owner: "PageUnseenPlacement.standIn", clock: clock)
        standInLimit = limit
        limit.schedule(after: picture == nil ? Self.groundLimit : Self.pictureLimit) { @MainActor [weak self] in self?.endStandIn() }
        page.whenPainted { [weak self] in self?.endStandIn() }
    }

    /// The page painted, or the stand-in's limit passed: the page is back across its host, and the picture goes once
    /// the page drew there.
    private func endStandIn() {
        guard standsIn else { return }
        standsIn = false
        standInLimit?.cancel()
        standInLimit = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        endUnseen()
        CATransaction.commit()
        guard let picture else { return }
        self.picture = nil
        guard let page = content as? PageWebView else { return picture.removeFromSuperview() }
        page.afterNextFrame { picture.removeFromSuperview() }
    }
}

/// The kept picture a page stands over (``PageUnseenPlacement/standIn(over:top:clock:)``): drawn top-left at its size
/// in points. It takes no click and is nothing to accessibility.
final class PageStandInPicture: NSView {
    private let image: NSImage
    private var appliedContentsScale: CGFloat?
    var onDrawContents: (@MainActor () -> Void)?

    init(_ image: NSImage) {
        self.image = image
        super.init(frame: NSRect(origin: .zero, size: image.size))
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.contentsGravity = .topLeft
        setAccessibilityElement(false)
        draw(at: 2)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        if let window { draw(at: window.backingScaleFactor) }
    }

    func draw(at scale: CGFloat) {
        let recommended = image.recommendedLayerContentsScale(scale)
        guard appliedContentsScale != recommended || layer?.contents == nil else { return }
        appliedContentsScale = recommended
        layer?.contentsScale = recommended
        layer?.contents = image.layerContents(forContentsScale: recommended)
        onDrawContents?()
    }
}
