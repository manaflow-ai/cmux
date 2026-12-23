#if os(iOS)
import CmuxMetalTranscriptCore
import QuartzCore
import UIKit

/// The layer the transcript draws into, behind the scroll view.
private final class MetalLayerView: UIView {
    let metalLayer = CAMetalLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.addSublayer(metalLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        metalLayer.frame = bounds
        CATransaction.commit()
    }
}

/// The phone host: a CAMetalLayer under a transparent UIScrollView, so scrolling is UIKit's own (its physics,
/// rubber band, status-bar tap to top, VoiceOver's three-finger scroll) while every pixel of the transcript is
/// Metal. The scroll view's content is empty; its content size is the document's height. Redraws on a 120 Hz
/// display link only while something changes.
public final class MetalTranscriptUIView: UIView, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    public let surface: TranscriptSurface
    public let scrollView = UIScrollView()
    public var onOpenLink: ((URL) -> Void)?
    /// A control in the transcript was tapped (item id, action): the host runs what its UIKit row runs.
    public var onControl: ((_ itemID: String, _ action: String) -> Void)?
    /// The control `onControl` runs for, in this view's coordinates (a menu or popover anchors on it).
    public internal(set) var controlFrame: CGRect?
    /// The block of the control `onControl` runs for (the host finds which part of its item it is, a code fence).
    public internal(set) var controlBlock: Int?
    private let metalView = MetalLayerView()
    private var link: CADisplayLink?
    private var idleTicks = 0
    /// Set while this view moves the scroll view itself (anchoring, following the bottom), so the delegate does
    /// not read it as the reader's scroll.
    private var settingOffset = false
    private var lastSyncedOffset: Double = 0
    /// The text as UIKit's text system sees it (selection, handles, loupe, edit menu): the scroll view's content.
    private(set) lazy var textView = TranscriptTextView(host: self)
    private var accessibilityCache: [UIAccessibilityElement]?
    private(set) lazy var controlPress = TranscriptControlPress(host: self)

    public init?(metrics: TranscriptMetrics = .phone, presenter: TranscriptPresenter = DefaultTranscriptPresenter()) {
        guard let surface = TranscriptSurface(metrics: metrics, scale: UIScreen.main.scale, presenter: presenter) else {
            return nil
        }
        self.surface = surface
        surface.renderer.atlas.iconSource = symbolImage
        super.init(frame: .zero)
        addSubview(metalView)
        addSubview(scrollView)
        surface.configure(metalView.metalLayer)
        scrollView.delegate = self
        scrollView.backgroundColor = .clear
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.alwaysBounceVertical = true
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.scrollsToTop = true
        scrollView.addSubview(textView)
        // Links and ending a selection; beside the text interaction's own taps, never instead of them.
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        tap.delegate = self
        scrollView.addGestureRecognizer(tap)
        controlPress.addTarget(self, action: #selector(controlTapped(_:)))
        scrollView.addGestureRecognizer(controlPress)
        surface.onFrame = { [weak self] in self?.frameDrawn() }
        surface.onStale = surface.onFrame
        // Background layout lands after the link may have paused (idle): the viewport moved (following the bottom,
        // keeping the anchor), so the link runs again to draw it. Without this the first screen of a chat kept the
        // estimates' bottom until the next touch.
        let landed = surface.viewport.onBackgroundLayout
        surface.viewport.onBackgroundLayout = { [weak self] in
            landed?()
            self?.startLink()
        }
        updatePalette()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    // MARK: Frame loop

    public func setNeedsRedraw() {
        surface.setNeedsDraw()
        startLink()
    }

    private func startLink() {
        if link == nil, window != nil {
            let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
            link.add(to: .main, forMode: .common)
            self.link = link
        }
        link?.isPaused = false
        idleTicks = 0
    }

    public private(set) var refreshInterval: CFTimeInterval = 1.0 / 120
    public var onTick: ((CADisplayLink) -> Void)? {
        didSet { if onTick != nil { startLink() } }
    }

    @objc private func tick(_ link: CADisplayLink) {
        refreshInterval = link.targetTimestamp - link.timestamp
        onTick?(link)
        let moving = scrollView.isTracking || scrollView.isDecelerating
        surface.inMotion = moving || onTick != nil
        if surface.drawIfNeeded(layer: metalView.metalLayer, showsIndicator: false) || moving {
            idleTicks = 0
        } else {
            idleTicks += 1
            if idleTicks > 4 { link.isPaused = true }
        }
    }

    override public func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            link?.invalidate()
            link = nil
        } else {
            metalView.metalLayer.contentsScale = window?.screen.scale ?? UIScreen.main.scale
            setNeedsRedraw()
        }
    }

    override public func layoutSubviews() {
        super.layoutSubviews()
        metalView.frame = bounds
        // A new frame can make UIKit move the offset (and call `scrollViewDidScroll`) before the viewport knows the
        // new height: that is not the reader scrolling, and taken as one it stopped a chat following its bottom.
        settingOffset = true
        scrollView.frame = bounds
        settingOffset = false
        let scale = metalView.metalLayer.contentsScale
        metalView.metalLayer.drawableSize = CGSize(width: max(1, bounds.width * scale), height: max(1, bounds.height * scale))
        surface.resize(width: bounds.width, height: bounds.height)
        syncScrollView()
        setNeedsRedraw()
    }

    override public func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        updatePalette()
    }

    private func updatePalette() {
        surface.setDark(traitCollection.userInterfaceStyle == .dark)
        setNeedsRedraw()
    }

    /// After a frame: the content size follows the document's height (estimates turned exact), and the offset
    /// follows the viewport's anchoring.
    private func frameDrawn() {
        syncScrollView()
        textView.documentChanged()
        accessibilityCache = nil
    }

    /// The viewport moved on its own (a block laid out for a selection query): the scroll view follows.
    func contentMoved() {
        syncScrollView()
        setNeedsRedraw()
    }

    /// A selection handle held past an edge scrolls the transcript, as the reader's scroll would.
    func autoscroll(by delta: CGFloat) {
        let maximum = max(0, scrollView.contentSize.height - scrollView.bounds.height)
        let y = min(max(0, scrollView.contentOffset.y + delta), maximum)
        guard y != scrollView.contentOffset.y else { return }
        scrollView.contentOffset.y = y
    }

    private func syncScrollView() {
        let height = CGFloat(surface.document.totalHeight)
        settingOffset = true
        if abs(scrollView.contentSize.height - height) > 0.5 || scrollView.contentSize.width != bounds.width {
            scrollView.contentSize = CGSize(width: bounds.width, height: height)
        }
        // The viewport moved on its own (anchoring, following the bottom, a jump): move the scroll view by the same
        // amount, which keeps a rubber band's overshoot and a fling's momentum.
        let moved = surface.viewport.offset - lastSyncedOffset
        if !scrollView.isTracking && !scrollView.isDecelerating {
            // At rest there is no rubber band: the scroll view sits where the viewport is. (Moving it by `moved`
            // alone left it behind when UIKit had moved it too, and the frame was drawn shifted by the difference.)
            if abs(Double(scrollView.contentOffset.y) - surface.viewport.offset) > 0.25 {
                scrollView.contentOffset.y = CGFloat(surface.viewport.offset)
            }
        } else if abs(moved) > 0.25 {
            scrollView.contentOffset.y += CGFloat(moved)
        }
        lastSyncedOffset = surface.viewport.offset
        let overscroll = Double(scrollView.contentOffset.y) - surface.viewport.offset
        surface.overscroll = overscroll
        settingOffset = false
    }

    // MARK: Content

    // A selection stays on its text through every change: the surface keeps it through `append`, `appendText` and
    // `replaceItem`; across `setItems` (which clears it) it is kept by item id here.
    public func setItems(_ items: [TranscriptItem]) { setItems(items, keepingReader: false) }

    /// `keepingReader`: a rebuild of the same transcript (see `TranscriptSurface.setItems(_:keepingReader:passing:)`).
    public func setItems(_ items: [TranscriptItem], keepingReader: Bool, passing moves: (String) -> Bool = { _ in false }) {
        let saved = textView.save()
        change(from: 0) { surface.setItems(items, keepingReader: keepingReader, passing: moves) }
        textView.restore(saved)
    }
    public func append(_ items: [TranscriptItem]) {
        change(from: max(0, surface.document.blockCount - 1)) { surface.append(items) }
    }
    public func appendText(_ text: [UInt8]) {
        // Streamed text re-scans the newest item from the block before its last; a card is scanned again whole.
        let document = surface.document
        var from = 0
        if let last = document.items.last {
            let first = document.firstBlock(ofItem: document.items.count - 1)
            from = last.kind == .text || last.kind == .thought ? max(first, document.blockCount - 2) : first
        }
        change(from: from) { surface.appendText(text) }
    }
    public func replaceItem(at index: Int, with item: TranscriptItem) {
        change(from: surface.document.firstBlock(ofItem: index)) { surface.replaceItem(at: index, with: item) }
    }

    /// A document change from `block` on, with UIKit's text system told around it (so it drops positions it holds
    /// into the old text) and the text view's per-block lengths forgotten from that block.
    private func change(from block: Int, _ mutate: () -> Void) {
        textView.textWillChange(from: block)
        mutate()
        textView.textDidChange(from: block)
        contentChanged()
    }

    private func contentChanged() {
        syncScrollView()
        textView.documentChanged()
        setNeedsRedraw()
    }
    public func scrollToBottom() { surface.viewport.scrollToBottom(); syncScrollView(); setNeedsRedraw() }

    /// Takes the reader to the first or the last item. Of a long way only the last screen is ridden; `still`: at once.
    public func jump(toTop: Bool, still: Bool) {
        let viewport = surface.viewport
        if toTop { viewport.glide(by: -viewport.maxOffset, still: still) } else { viewport.rideToEnd(still: still) }
        syncScrollView()
        setNeedsRedraw()
    }

    // MARK: UIScrollViewDelegate

    public func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard !settingOffset else { return }
        surface.setOffset(Double(scrollView.contentOffset.y), byReader: true)
        lastSyncedOffset = surface.viewport.offset
        // Past an edge (the rubber band), the viewport stays clamped and the frame is drawn shifted.
        surface.overscroll = Double(scrollView.contentOffset.y) - surface.viewport.offset
        startLink()
    }

    public func scrollViewWillBeginDragging(_ scrollView: UIScrollView) { controlPress.cancelPress() }

    /// UIKit's own way there would stop where the first frame moves the reader (a height worked out, a page put in above them).
    public func scrollViewShouldScrollToTop(_ scrollView: UIScrollView) -> Bool {
        jump(toTop: true, still: UIAccessibility.isReduceMotionEnabled)
        return false
    }

    // MARK: Gestures, selection, copy

    /// A tap ends a live selection (as in Safari and Notes); with none, a tap on a link opens it. The text
    /// interaction's own tap may have ended the selection a moment before this runs: that tap is not a link's.
    @objc private func tapped(_ gesture: UITapGestureRecognizer) {
        // A control's tap is the control's (`TranscriptControlPress`): no link under it, and a selection stays.
        if surface.viewport.control(at: gesture.location(in: self)) != nil { return }
        // The lift of the hold that made the selection.
        if textView.selectedThisTouch { return }
        if textView.hasSelection {
            textView.clearSelection()
            return
        }
        guard CACurrentMediaTime() - textView.clearedAt > 0.35 else { return }
        guard let url = surface.link(at: gesture.location(in: self)) else { return }
        if let onOpenLink { onOpenLink(url) } else { UIApplication.shared.open(url) }
    }

    public func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                                  shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }


    // MARK: Accessibility

    override public var isAccessibilityElement: Bool {
        get { false }
        set {}
    }

    override public var accessibilityElements: [Any]? {
        get {
            if let accessibilityCache { return accessibilityCache }
            let text = surface.accessibilityItems(width: bounds.width).map { item -> UIAccessibilityElement in
                let element = UIAccessibilityElement(accessibilityContainer: self)
                element.accessibilityLabel = item.label
                element.accessibilityTraits = item.links.isEmpty ? .staticText : [.staticText, .link]
                element.accessibilityFrameInContainerSpace = item.frame
                return element
            }
            // In reading order: a control between the text above and below it.
            let elements = (text + controlElements()).sorted {
                let a = $0.accessibilityFrameInContainerSpace, b = $1.accessibilityFrameInContainerSpace
                return a.minY != b.minY ? a.minY < b.minY : a.minX < b.minX
            }
            accessibilityCache = elements
            return elements
        }
        set {}
    }

    override public func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
        let page = Double(bounds.height) * 0.8
        switch direction {
        case .up: surface.scroll(by: -page)
        case .down: surface.scroll(by: page)
        default: return false
        }
        syncScrollView()
        setNeedsRedraw()
        UIAccessibility.post(notification: .pageScrolled, argument: nil)
        return true
    }
}

/// An SF Symbol (or asset) as a mask image at a size in points, for the atlas.
private func symbolImage(_ name: String, _ size: CGSize, _ scale: CGFloat) -> CGImage? {
    let configuration = UIImage.SymbolConfiguration(pointSize: size.height * 0.9, weight: .regular)
    guard let symbol = UIImage(systemName: name, withConfiguration: configuration) ?? UIImage(named: name) else {
        return nil
    }
    let format = UIGraphicsImageRendererFormat()
    format.scale = scale
    let rendered = UIGraphicsImageRenderer(size: size, format: format).image { _ in
        let aspect = symbol.size.width / max(1, symbol.size.height)
        var drawn = CGSize(width: size.height * aspect, height: size.height)
        if drawn.width > size.width { drawn = CGSize(width: size.width, height: size.width / aspect) }
        symbol.withTintColor(.black).draw(in: CGRect(x: (size.width - drawn.width) / 2,
                                                     y: (size.height - drawn.height) / 2,
                                                     width: drawn.width, height: drawn.height))
    }
    return rendered.cgImage
}
#endif
