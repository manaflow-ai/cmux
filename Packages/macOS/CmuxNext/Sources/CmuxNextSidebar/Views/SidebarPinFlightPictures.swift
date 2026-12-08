import AppKit
import CmuxNextDesign
import QuartzCore

/// A row's pin as a flight card draws it: its glyph, ink and opacity, and its frame. No image: only the place a pin
/// goes (a list row's Pin slot, hidden at rest).
struct SidebarPinGlyph {
    let image: NSImage?
    let tint: NSColor?
    let alpha: CGFloat
    let frame: NSRect
}

/// What a flight card draws of one row, in the card's coordinates: the row without its name and pin, its name, and its pin.
struct SidebarPinCardParts {
    struct Part {
        let image: NSImage
        let frame: NSRect
    }
    let row: Part?
    let name: Part?
    let pin: SidebarPinGlyph?
}

/// A Pin flight card's content: the row as it was, then the row where it lands. The card moves only up or down, and
/// each row's picture keeps its own place across it, so the parts the two rows draw in one place (the ⋮ and the ✕, the
/// fill) crossfade where they are as the card starts to move: nothing else shifts sideways (Lucas 2026-12-01: "we
/// should only move the pin and the text"). The name moves, from where the first row draws it to where the second
/// does, crossfading on the way; and the row has one pin (Lucas 2026-12-01: "when the user pins a workspace, the pin
/// slides to the left, and that becomes the way that they can unpin"), which rides over both, from the row's hover Pin
/// to the tile's leading pin, and back on Unpin, where it fades as it reaches the row's Pin slot.
final class SidebarPinFlightPictures: NSView {
    private let fromRow = NSImageView()
    private let toRow = NSImageView()
    private let fromName = NSImageView()
    private let toName = NSImageView()
    private let pin = NSImageView()
    /// The card carries the row's pin from the start (the first picture leaves it out).
    private(set) var carriesPin = false

    init(from parts: SidebarPinCardParts) {
        super.init(frame: .zero)
        wantsLayer = true
        for view in [toRow, fromRow, toName, fromName, pin] {
            view.imageScaling = .scaleNone
            view.imageAlignment = .alignTopLeft // an image never re-centers in a frame of another size
            view.wantsLayer = true
            addSubview(view)
        }
        pin.imageScaling = .scaleProportionallyUpOrDown
        toRow.alphaValue = 0
        toName.alphaValue = 0
        place(fromRow, parts.row)
        place(fromName, parts.name)
        if let glyph = parts.pin, glyph.image != nil {
            show(glyph)
            carriesPin = true
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    nonisolated override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Shows `parts`, the row where the card lands, in place of the first row, on one crossfade: the row's picture in
    /// its place, the name sliding from the first row's name to its own, the pin to its pin.
    func arrive(_ parts: SidebarPinCardParts) {
        guard parts.row != nil else { return }
        place(toRow, parts.row)
        let start = fromName.frame
        place(toName, parts.name)
        crossfade(fromRow, to: 0)
        crossfade(toRow, to: 1)
        crossfade(fromName, to: 0)
        crossfade(toName, to: 1)
        if let end = parts.name?.frame, fromName.image != nil {
            // Both names ride one path, from the first's place to the second's: one name, moving. Each keeps its own
            // size (the two labels differ in width), so the first name's text does not shift inside a wider frame.
            let moved = NSRect(origin: end.origin, size: start.size)
            Motion.withoutAnimation { fromName.frame = moved }
            slide(fromName, from: start, to: moved)
            slide(toName, from: NSRect(origin: start.origin, size: end.size), to: end)
        }
        carryPin(to: parts.pin)
    }

    private func crossfade(_ view: NSView, to opacity: Float) {
        let start = view.layer?.presentation()?.opacity ?? Float(view.alphaValue)
        Motion.withoutAnimation { view.alphaValue = CGFloat(opacity) }
        if let layer = view.layer { Motion.sidebar.set(layer, "opacity", to: opacity, fade: .crossfade, from: start) }
    }

    /// Springs `view` (at `end` now) from `start` on the card's move spring.
    private func slide(_ view: NSView, from start: NSRect, to end: NSRect) {
        guard Motion.sidebar.animatesMovement(in: window), start.origin != end.origin, let layer = view.layer else { return }
        let offset = NSPoint(x: start.minX - end.minX, y: start.minY - end.minY)
        let slide = Motion.sidebar.springAnimation(.move, "position", from: NSValue(point: offset), to: NSValue(point: .zero))
        slide.isAdditive = true
        layer.add(slide, forKey: "pinFlight.slide")
    }

    /// The pin slides to `target` on the card's spring: it turns into the new row's pin there, or fades as it reaches a
    /// slot with no pin (an Unpin's row at rest shows none). No target: it fades where it is.
    private func carryPin(to target: SidebarPinGlyph?) {
        guard carriesPin else { return }
        let moves = Motion.sidebar.animatesMovement(in: window)
        guard let target, let layer = pin.layer else {
            if let layer = pin.layer { Motion.sidebar.set(layer, "opacity", to: Float(0), fade: .fadeOut) }
            Motion.withoutAnimation { pin.alphaValue = 0 }
            return
        }
        let start = pin.frame
        let size = target.image == nil ? start.size : target.frame.size
        let end = NSRect(x: target.frame.midX - size.width / 2, y: target.frame.midY - size.height / 2, width: size.width, height: size.height)
        Motion.withoutAnimation { pin.frame = end }
        slide(pin, from: NSRect(origin: NSPoint(x: start.midX - size.width / 2, y: start.midY - size.height / 2), size: size), to: end)
        if target.image != nil {
            // The hover Pin's outline turns into the pinned mark (and back) on the way.
            let fade = Motion.crossfadeAction
            fade.duration = Motion.sidebar.duration(MotionFade.crossfade)
            layer.add(fade, forKey: "pinFlight.glyph")
            show(target, frame: end)
            return
        }
        // No pin where it goes: it reaches the slot and fades there.
        let before = Float(pin.alphaValue)
        Motion.withoutAnimation { pin.alphaValue = 0 }
        guard moves else { return }
        // It holds for the first half of the move, then fades out as it comes into the slot.
        let hold = Motion.sidebar.duration(MotionSpring.move) * 0.45
        layer.add(Motion.sidebar.scheduledFade(.fadeOut, "opacity", from: before, to: Float(0), after: hold, on: layer), forKey: "pinFlight.out")
    }

    private func show(_ glyph: SidebarPinGlyph, frame: NSRect? = nil) {
        pin.image = glyph.image
        pin.contentTintColor = glyph.tint
        Motion.withoutAnimation {
            pin.alphaValue = glyph.alpha
            pin.frame = frame ?? glyph.frame
        }
    }

    private func place(_ view: NSImageView, _ part: SidebarPinCardParts.Part?) {
        view.image = part?.image
        view.frame = part?.frame ?? .zero
    }
}
