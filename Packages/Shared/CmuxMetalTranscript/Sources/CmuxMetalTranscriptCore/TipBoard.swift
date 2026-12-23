import CoreGraphics

/// What the pointer's rest on a part of a block brings up: the name of a button that is a glyph alone, or all of what is short there.
public struct PlacedTip {
    /// Block coordinates.
    public var rect: CGRect
    /// Over `rect` where there is room for it, not under it.
    public var isAbove: Bool
    private let said: () -> String
    /// Made when it comes up: a date costs more than the line it is on.
    public var words: String { said() }

    public init(rect: CGRect, words: @escaping @autoclosure () -> String, isAbove: Bool = false) {
        self.rect = rect; self.said = words; self.isAbove = isAbove
    }
}

extension LaidBlock {
    /// How many it has: its controls' and then ``tips``.
    func tip(_ index: Int) -> PlacedTip? {
        guard index >= controls.count else {
            let control = controls[index]
            return control.tip.isEmpty ? nil : PlacedTip(rect: control.plate ?? control.rect, words: control.tip)
        }
        return index - controls.count < tips.count ? tips[index - controls.count] : nil
    }

    /// The one under `point`: a control's before what it stands on.
    func tipIndex(at point: CGPoint) -> Int? {
        if let index = controlIndex(at: point), !controls[index].tip.isEmpty { return index }
        return tips.lastIndex { $0.rect.contains(point) }.map { controls.count + $0 }
    }
}

/// A transcript's tooltip (webviews `ui/titleTooltips.ts`, `ui/hoverIntent.ts`): the first comes once the pointer has rested on
/// something for a moment, the next at once while the last one is still fresh, and all go in one frame. A press, a key or a scroll puts
/// one away until the pointer is on something else.
public final class TipBoard {
    static let wait = 0.25, warm = 0.5, quiet = 0.15
    static let gap: CGFloat = 4, edge: CGFloat = 4
    public static let widest: CGFloat = 320

    /// What the pointer is on, by the item, the block of it and that one's tip: an edit elsewhere moves none of these.
    private struct Target: Equatable { var id: String, block: Int, tip: Int }

    private let viewport: TranscriptViewport
    private var target: Target?
    /// When it comes. Nil: it was put away.
    private var due: Double?
    private var isUp = false
    /// Until when the next one comes at once, and until when a scroll keeps every one away.
    private var warmUntil = -Double.infinity, quietUntil = -Double.infinity
    private var offset = 0.0

    /// What the last frame drew.
    public private(set) var shown: (card: NoteCard, frame: CGRect)?

    public init(viewport: TranscriptViewport) { self.viewport = viewport }

    /// The pointer moved to `point` (nil: off the transcript, or onto what stands over it). Returns whether a frame draws otherwise now.
    @discardableResult
    public func point(at point: CGPoint?, now: Double) -> Bool {
        let document = viewport.document
        let next = point.flatMap(viewport.tip(at:)).map { hit in
            let item = Int(document.blocks[hit.block].item)
            return Target(id: document.items[item].id, block: hit.block - document.firstBlock(ofItem: item), tip: hit.tip)
        }
        guard next != target else { return false }
        let went = isUp
        if isUp { warmUntil = now + Self.warm }
        (target, isUp) = (next, false)
        due = next == nil ? nil : now < quietUntil ? quietUntil + Self.wait : now < warmUntil ? now : now + Self.wait
        return went || isDue(now)
    }

    /// A press, a key, a menu: it goes, and does not come again where the pointer is. Returns whether one was up.
    @discardableResult
    public func dismiss() -> Bool {
        let went = isUp
        (isUp, due, warmUntil) = (false, nil, -.infinity)
        return went
    }

    /// Whether one is to come, and whether the next frame has it.
    public var isWaiting: Bool { due != nil && !isUp }
    public func isDue(_ now: Double) -> Bool { isWaiting && due.map { $0 <= now } == true }

    private func scrolled(_ now: Double) {
        if now >= quietUntil { dismiss() } else if due != nil, !isUp { due = now + Self.quiet + Self.wait }
        quietUntil = now + Self.quiet
    }

    /// Places it among the blocks a frame draws, `screen`, in a view `width` wide.
    public func frame(_ screen: [TranscriptViewport.VisibleBlock], width: CGFloat, now: Double) {
        if viewport.offset != offset {
            offset = viewport.offset
            scrolled(now)
        }
        shown = nil
        guard let target, let due, now >= due else { return }
        guard let (tip, anchor, words) = place(of: target, on: screen), let card = viewport.document.presenter.drawn(.tip(words), context: viewport.document.context) else {
            dismiss()
            return
        }
        isUp = true
        shown = (card, CGRect(origin: Self.origin(card.size, beside: anchor, above: tip.isAbove, in: CGSize(width: width, height: viewport.height)), size: card.size))
    }

    private func place(of target: Target, on screen: [TranscriptViewport.VisibleBlock]) -> (PlacedTip, CGRect, String)? {
        let document = viewport.document
        for block in screen {
            let item = Int(document.blocks[block.index].item)
            guard document.items[item].id == target.id, block.index - document.firstBlock(ofItem: item) == target.block, let tip = block.block.tip(target.tip),
                  let anchor = block.shown(tip.rect.offsetBy(dx: 0, dy: CGFloat(block.y))) else { continue }
            // A button that just did it says so.
            let controls = block.block.controls, done = controls.indices.contains(target.tip) ? viewport.done(controls[target.tip], of: block.index) : nil
            return (tip, anchor, done ?? tip.words)
        }
        return nil
    }

    /// Under `anchor` and in its middle, or over it, on the other side where that has no room; never past the view's edges.
    static func origin(_ size: CGSize, beside anchor: CGRect, above: Bool, in view: CGSize) -> CGPoint {
        let under = max(edge, anchor.maxY + gap), over = anchor.minY - gap - size.height
        let fits = under + size.height + edge <= view.height
        let left = min(max(edge, anchor.midX - size.width / 2), max(edge, view.width - edge - size.width))
        return CGPoint(x: left.rounded(), y: ((above ? over >= edge || !fits : !fits) ? max(edge, over) : under).rounded())
    }
}
