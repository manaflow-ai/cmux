import CmuxMetalTranscriptCore
import CoreGraphics
import Foundation
import QuartzCore

/// What the Mac and phone views share: the document, the reader's viewport, the renderer, the selection, and the
/// redraw bookkeeping. The views only turn platform events into calls on this.
public final class TranscriptSurface {
    public let document: TranscriptDocument
    public let viewport: TranscriptViewport
    let renderer: TranscriptRenderer
    public var selection: TranscriptSelection? { didSet { needsDraw = true } }
    public private(set) var needsDraw = true
    /// Visible items as of the last frame (VoiceOver).
    public private(set) var lastVisible: [TranscriptViewport.VisibleBlock] = []
    /// When the reader last scrolled (the scroll indicator shows for a moment after).
    private var lastScroll: CFTimeInterval = 0
    /// Set while a bench or a gesture moves the transcript, so frame statistics count presented frames.
    public var inMotion = false
    public var stats: FrameStats { renderer.stats }
    public var onFrame: (() -> Void)?
    /// How far past an edge the phone's scroll view is (its rubber band): the frame draws shifted by it.
    public var overscroll: Double = 0 { didSet { if overscroll != oldValue { needsDraw = true } } }

    public init?(metrics: TranscriptMetrics, scale: CGFloat,
                 presenter: TranscriptPresenter = DefaultTranscriptPresenter(), fonts: TranscriptFonts? = nil) {
        let fonts = fonts ?? TranscriptFonts(metrics: metrics)
        guard let renderer = TranscriptRenderer(fonts: fonts, scale: scale) else { return nil }
        self.renderer = renderer
        document = TranscriptDocument(metrics: metrics, fonts: fonts, presenter: presenter)
        renderer.palette = presenter.palette(dark: false)
        viewport = TranscriptViewport(document: document)
        viewport.onBackgroundLayout = { [weak self] in self?.setNeedsDraw() }
    }

    public func setNeedsDraw() { needsDraw = true }

    public var palette: TranscriptPalette {
        get { renderer.palette }
        set { renderer.palette = newValue; needsDraw = true }
    }

    /// The presenter's palette for an appearance.
    public func setDark(_ dark: Bool) { palette = document.presenter.palette(dark: dark) }

    // MARK: Content

    public func setItems(_ items: [TranscriptItem]) {
        document.setItems(items)
        selection = nil
        viewport.scrollToBottom()
        needsDraw = true
    }

    public func append(_ items: [TranscriptItem]) {
        document.append(items)
        viewport.contentChanged()
        needsDraw = true
    }

    public func appendText(_ text: [UInt8]) {
        document.appendText(text)
        viewport.contentChanged()
        needsDraw = true
    }

    public func replaceItem(at index: Int, with item: TranscriptItem) {
        let anchor = viewport.anchorBlock
        let before = document.totalHeight
        let firstBlock = document.firstBlock(ofItem: index)
        document.replaceItem(at: index, with: item)
        if firstBlock < anchor { viewport.applyHeightChange(block: firstBlock, delta: document.totalHeight - before, anchor: anchor) }
        viewport.contentChanged()
        needsDraw = true
    }

    public func setImage(_ image: CGImage?, forItemID id: String) {
        renderer.setImage(image, for: id)
        needsDraw = true
    }

    // MARK: Geometry

    public func resize(width: CGFloat, height: CGFloat) {
        viewport.setWidth(width)
        viewport.setHeight(Double(height))
        needsDraw = true
    }

    public func scroll(by delta: Double) {
        guard delta != 0 else { return }
        viewport.scroll(by: delta)
        lastScroll = CACurrentMediaTime()
        needsDraw = true
    }

    public func setOffset(_ offset: Double, byReader: Bool) {
        viewport.setOffset(offset, byReader: byReader)
        if byReader { lastScroll = CACurrentMediaTime() }
        needsDraw = true
    }

    // MARK: Drawing

    /// Draws when something changed. `showsIndicator` draws the Mac's own scroll indicator (the phone uses its
    /// scroll view's).
    @discardableResult
    public func drawIfNeeded(layer: CAMetalLayer, showsIndicator: Bool) -> Bool {
        let now = CACurrentMediaTime()
        let indicatorVisible = showsIndicator && now - lastScroll < 1.2
        guard needsDraw || indicatorVisible || inMotion else { return false }
        needsDraw = false
        var overlay = TranscriptRenderer.Overlay(selection: selection, scrollIndicator: nil, shift: Float(-overscroll))
        if indicatorVisible { overlay.scrollIndicator = indicatorRect(width: layer.bounds.width) }
        renderer.draw(layer: layer, viewport: viewport, overlay: overlay, active: inMotion || indicatorVisible)
        lastVisible = viewport.lastFrameVisible
        onFrame?()
        if indicatorVisible { needsDraw = true } // fade window: keep drawing until it closes
        return true
    }

    func configure(_ layer: CAMetalLayer) { renderer.configure(layer) }

    private func indicatorRect(width: CGFloat) -> CGRect? {
        let total = document.totalHeight
        let height = viewport.height
        guard total > height, height > 0 else { return nil }
        let knob = max(28, height * height / total)
        let y = (height - knob) * viewport.offset / max(1, viewport.maxOffset)
        return CGRect(x: width - 7, y: y, width: 4, height: knob)
    }

    // MARK: Accessibility, links, copy

    public func accessibilityItems(width: CGFloat) -> [TranscriptAccessibilityItem] {
        TranscriptAccessibilityItem.visible(lastVisible, document: document, width: width)
    }

    public func link(at point: CGPoint) -> URL? {
        viewport.link(at: point).flatMap(URL.init(string:))
    }

    public var selectedText: String? {
        guard let selection, !selection.isEmpty else { return nil }
        return selection.text(in: document)
    }

    /// Selects the whole block under `point` (a long press on the phone, a triple click on the Mac).
    public func selectBlock(at point: CGPoint) {
        guard let hit = viewport.hit(point) else { return }
        let laid = document.laidBlock(hit.index).block
        selection = TranscriptSelection(anchor: TranscriptPosition(block: hit.index, index: 0),
                                        focus: TranscriptPosition(block: hit.index, index: (laid.text as NSString).length))
    }

    /// Selects the word under `point` (a double click).
    public func selectWord(at point: CGPoint) {
        guard let position = viewport.position(at: point) else { return }
        let text = document.laidBlock(position.block).block.text as NSString
        guard text.length > 0 else { return }
        var range = NSRange(location: 0, length: 0)
        let index = min(position.index, text.length - 1)
        text.enumerateSubstrings(in: NSRange(location: 0, length: text.length), options: .byWords) { _, wordRange, _, stop in
            if NSLocationInRange(index, wordRange) { range = wordRange; stop.pointee = true }
        }
        if range.length == 0 { range = NSRange(location: index, length: 1) }
        selection = TranscriptSelection(anchor: TranscriptPosition(block: position.block, index: range.location),
                                        focus: TranscriptPosition(block: position.block, index: NSMaxRange(range)))
    }
}
