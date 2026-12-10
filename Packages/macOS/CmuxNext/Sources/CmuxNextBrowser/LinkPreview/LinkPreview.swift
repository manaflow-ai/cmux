import AppKit
import CmuxNextWakeups

/// The Shift-hover link preview (CMUX-2260) of one chrome (its ``PageFloatingOverlays``). The chrome
/// reports its tab's hovered link (``BrowserTab/linkStatus``, Chromium's) through ``hover(_:in:)``;
/// Shift is read from the flags-changed events a local monitor gets only while a link is hovered. The
/// card shows near the pointer on the chrome's page (``LinkPreviewModel`` says when); its page
/// (``LinkPreviewPage``) is made for a read and let go with the card, so no preview costs a web
/// process while none shows. Event driven: one wake at the model's next change, replaced by any newer event.
@MainActor
final class LinkPreview {
    private var model = LinkPreviewModel()
    private weak var chrome: BrowserChromeView?
    /// The page the card shows, while it reads (tests, diagnostics).
    private(set) var page: LinkPreviewPage?
    /// The card shown now, if any (tests, diagnostics).
    private(set) var card: LinkPreviewCardView?
    private var shiftMonitor: Any?
    /// The one wake at the model's next change.
    private let wake = DemandTimer(owner: "LinkPreview.next")
    /// The time now and whether Shift is down: a test sets its own.
    var now: () -> ContinuousClock.Instant = { .now }
    var shiftHeld: () -> Bool = { NSEvent.modifierFlags.contains(.shift) }
    /// Where the pointer is, in screen coordinates.
    var pointer: () -> CGPoint = { NSEvent.mouseLocation }

    /// `chrome`'s tab hovers `address` (nil: no link).
    func hover(_ address: String?, in chrome: BrowserChromeView) {
        self.chrome = chrome
        let now = now()
        if address != nil, shiftMonitor == nil {
            model.shift(shiftHeld(), at: now)
            // AppKit calls a local monitor on the main thread (the module's isolation).
            shiftMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
                self?.shiftChanged(event.modifierFlags.contains(.shift))
                return event
            }
        }
        model.hover(address, at: now)
        if address == nil, let shiftMonitor {
            NSEvent.removeMonitor(shiftMonitor)
            self.shiftMonitor = nil
        }
        render()
    }

    /// Shift went down or up while a link is hovered.
    func shiftChanged(_ down: Bool) {
        model.shift(down, at: now())
        render()
    }

    private func render() {
        let now = now()
        if let deadline = model.nextChange(at: now) {
            wake.schedule(after: now.duration(to: deadline), reason: "link preview step") { @MainActor [weak self] in self?.render() }
        } else {
            wake.cancel()
        }
        switch model.phase(at: now) {
        case .none: hide()
        case .outline(let url): place().show(url, page: nil)
        case .read(let url):
            let page = page ?? LinkPreviewPage()
            self.page = page
            page.read(url)
            place().show(url, page: page.view)
        }
    }

    /// The card on the current chrome's page, made and placed below and right of the pointer the first time.
    private func place() -> LinkPreviewCardView {
        if let card { return card }
        let made = LinkPreviewCardView()
        card = made
        guard let chrome else { return made }
        chrome.pageOverlays.add(made, placement: .anchored(topLeft: anchor(in: chrome.contentContainer)), passesThroughClicks: true)
        chrome.syncPageOverlays()
        return made
    }

    private func hide() {
        guard let card else { return }
        self.card = nil
        chrome?.pageOverlays.remove(card)
        page?.stop()
        page = nil
    }

    /// Its pane closed: no wake and no Shift monitor outlive it (``PageFloatingOverlays``' deinit).
    func end() {
        wake.cancel()
        if let shiftMonitor { NSEvent.removeMonitor(shiftMonitor) }
        shiftMonitor = nil
    }

    /// Where the card's top left goes in `page` (points from its top left corner): 16 points below and
    /// right of the pointer, or above it when the page has no room below; inside the page.
    func anchor(in page: NSView) -> CGPoint {
        guard let window = page.window else { return CGPoint(x: 16, y: 16) }
        let point = page.convert(window.convertPoint(fromScreen: pointer()), from: nil)
        return Self.anchor(pointer: CGPoint(x: point.x, y: page.isFlipped ? point.y : page.bounds.height - point.y), page: page.bounds.size)
    }

    /// The card's top left for a pointer at `pointer` (from the page's top left) in a page of `page` size.
    static func anchor(pointer: CGPoint, page: CGSize, card: CGSize = LinkPreviewCardView.size) -> CGPoint {
        let below = pointer.y + 16, above = pointer.y - 16 - card.height
        let y = below + card.height <= page.height || above < 0 ? below : above
        return CGPoint(x: min(max(0, pointer.x + 16), max(0, page.width - card.width)), y: min(max(0, y), max(0, page.height - card.height)))
    }

    #if DEBUG
    /// Shows `address`'s preview on `chrome`'s page at once, read, as if Shift rested over that link a
    /// quarter of the way into the page (nil: takes it away). `debug.browser.page_status`, for captures.
    func debugShow(_ address: String?, in chrome: BrowserChromeView) {
        let saved = (now, shiftHeld, pointer), start = now()
        defer { (now, shiftHeld, pointer) = saved }
        shiftHeld = { address != nil }
        pointer = {
            let page = chrome.contentContainer
            let point = page.convert(NSPoint(x: page.bounds.width / 4, y: page.bounds.height * (page.isFlipped ? 0.2 : 0.8)), to: nil)
            return page.window?.convertPoint(toScreen: point) ?? .zero
        }
        hover(address, in: chrome)
        now = { start.advanced(by: .seconds(1)) }
        shiftChanged(address != nil)
    }
    #endif
}

extension PageFloatingOverlays {
    /// The chrome's Shift-hover link preview, made on the first hovered link.
    var linkPreview: LinkPreview { linkPreviewIfMade ?? { let made = LinkPreview(); linkPreviewIfMade = made; return made }() }
}
