import AppKit
@testable import CmuxNextTabs
import CmuxNextDesignTokens
import CmuxNextTestSupport
import Testing

/// The strip, model and window `TabDragNoOpDropTests` drags in: four tabs in a borderless window, every
/// intent the strip sends recorded in order.
@MainActor final class TabDragNoOpDropHarness {
    let model: TabStripModel
    let strip: TabStripView
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 120), styleMask: [.borderless], backing: .buffered, defer: false)
    private(set) var intents: [TabStripIntent] = []

    init(tabs: Int = 4) {
        model = TabStripModel(tabs: (0..<tabs).map { TabItem(id: TabID("t\($0)"), title: "Tab \($0)") }, selectedID: TabID("t0"))
        strip = TabStripView(model: model)
        strip.dragsWindowFromEmptySpace = false
        // The strip sits in the window's middle: a drag can leave it by the tear-off distance below.
        strip.frame = NSRect(x: 0, y: 40, width: 900, height: TabStripView.preferredHeight)
        window.contentView = NSView(frame: window.contentRect(forFrameRect: window.frame))
        window.contentView?.addSubview(strip)
        window.orderFrontRegardless()
        strip.layoutSubtreeIfNeeded()
        model.intentHandler = { [unowned self] intent in
            self.intents.append(intent)
            if case .select(let id) = intent { self.model.selectedID = id }
        }
    }

    var order: [String] { strip.presentedTabIDs.map(\.rawValue) }

    /// A point inside tab `id`, in window coordinates; `dx` from its leading edge, `dy` from the strip's middle.
    func point(_ id: String, dx: CGFloat = 30, dy: CGFloat = 0) throws -> CGPoint {
        let cell = try #require(strip.cells[TabID(id)], "no cell for \(id)")
        let inStrip = strip.convert(CGPoint(x: cell.frame.minX + dx, y: cell.frame.midY), from: strip.tabsClip)
        return strip.convert(CGPoint(x: inStrip.x, y: inStrip.y + dy), to: nil)
    }

    func event(_ type: NSEvent.EventType, at point: CGPoint) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                        windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                                        pressure: type == .leftMouseUp ? 0 : 1))
    }

    /// Presses at `from`, drags through `through` in small steps, and stays pressed.
    func drag(from: CGPoint, through: [CGPoint]) throws {
        strip.mouseDown(with: try event(.leftMouseDown, at: from))
        var last = from
        for target in through {
            for step in 1...8 {
                let t = CGFloat(step) / 8
                let p = CGPoint(x: last.x + (target.x - last.x) * t, y: last.y + (target.y - last.y) * t)
                strip.mouseDragged(with: try event(.leftMouseDragged, at: p))
            }
            last = target
        }
    }

    var reorders: [TabStripIntent] {
        intents.filter {
            switch $0 {
            case .reorder, .reorderTabs, .addToGroup, .removeFromGroup: true
            default: false
            }
        }
    }

    var handOff: TabDragStart? {
        intents.lazy.compactMap { if case .dragBegan(let start) = $0 { start } else { nil } }.first
    }

    /// Ends every move in flight but the dragged tab's: what moves after this, a release started.
    func settleNeighbours(of id: String) {
        for (key, cell) in strip.cells where key.rawValue != id { cell.layer.removeAllAnimations() }
        strip.newTabButton.layer?.removeAllAnimations()
    }

    /// The tabs other than `id` with a move in flight.
    func movingNeighbours(of id: String) -> [String] {
        strip.cells.filter { $0.key.rawValue != id && !($0.value.layer.animationKeys() ?? []).isEmpty }.map(\.key.rawValue).sorted()
    }
}
