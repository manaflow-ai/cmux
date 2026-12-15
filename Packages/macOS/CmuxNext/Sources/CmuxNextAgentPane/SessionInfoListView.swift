import AppKit
import CmuxNextDesign
import CmuxNextIcons
import CmuxNextWakeups
import CmuxVisibleRows

final class SessionInfoListView: NSView {
    override var isFlipped: Bool { true }
    /// The list's row work: lines configured, measured or moved, and items compared, per event.
    let listWork = ListWorkMeter()
    /// Keys measured in this placing pass: a line measured and framed in one pass is laid out once.
    var laidThisPass: Set<String> = []
    var items: [SessionInfoItem] = []
    /// Each item's key (its line's id, else its kind and place), and each key's index.
    var keys: [String] = []
    var indexByKey: [String: Int] = [:]
    /// Each item's slot: its top and the room it takes, by index, and the items in view (RowSlots).
    var slots = RowSlots(start: Double(SessionInfoMetrics.padding))
    /// View heights measured at `measuredWidth`, by key; an item without one has its estimate.
    var measured: [String: CGFloat] = [:]
    var measuredWidth: CGFloat = -1
    /// The list's views by key: the realized items, and a line outside them that holds the keyboard,
    /// a drag or a menu.
    var mounted: [String: NSView] = [:]
    /// Mounted keys the last model may have changed: each is compared once, when next realized.
    var stale: Set<String> = []
    /// Single-line text heights by font, for the estimates.
    var textHeights: [NSFont: CGFloat] = [:]
    var fit: (width: CGFloat, height: CGFloat)?
    var placing = false
    var scrolledWhilePlacing = false
    var ink = SessionInfoInk(colors: AgentPaneSessionInfoColors(), act: { _, _ in }, rect: { _ in nil }, move: { _, _, _ in }, flush: {})
    var pendingItems: [SessionInfoItem]?
    var pendingInk: SessionInfoInk?
    /// Clears a revealed row's highlight; a new reveal replaces the pending one.
    let revealTimer = DemandTimer(owner: "SessionInfo.reveal")
    var width: CGFloat = 0 { didSet { if width != oldValue { place() } } }
    /// The list's height changed (new items, a fold, a new width): the panel's frame follows it.
    var onHeightChange: (() -> Void)?
    /// A list in no sized scroll view yet realizes this much, about a panel's height.
    static let unsizedViewport: CGFloat = 800

    var mountedLines: [SessionInfoLineView] { subviews.compactMap { $0 as? SessionInfoLineView } }

    @discardableResult
    func show(_ items: [SessionInfoItem], ink: SessionInfoInk) -> Bool {
        if mountedLines.contains(where: { $0.isDragging || $0.isMenuOpen }) {
            pendingItems = items
            pendingInk = ink
            return false
        }
        let firstResponder = window?.firstResponder
        let focusedLine = firstResponder as? SessionInfoLineView
        let focusedIdentity = focusedLine?.line.id
        let focusedButton = firstResponder as? SessionInfoButtonView
        let focusedButtonLine = focusedButton.flatMap { button in
            mountedLines.first { $0.buttons.contains { $0 === button } }
        }
        let focusedButtonAction = focusedButton?.button.action
        let old = Dictionary(zip(keys, self.items), uniquingKeysWith: { first, _ in first })
        self.items = items
        self.ink = ink
        keys = Self.keys(for: items)
        indexByKey = Dictionary(keys.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        // An unchanged item keeps its measured height; a changed or new one is estimated until shown.
        // The keys and slots above are an index over the page's snapshot; the compares are the work.
        listWork.walked(measured.count)
        let kept = RowKeyDiff.unchanged(measured.keys, old: old, index: indexByKey, items: items)
        measured = measured.filter { kept.contains($0.key) }
        slots.reset(items.indices.map { Double(extent(at: $0)) })
        stale = Set(mounted.keys)
        fit = nil
        // Views stay in the list across a model change, so the scroll position and focus stay with them.
        place()
        if let focusedButtonLine, let focusedButtonAction,
           let line = mountedLines.first(where: { $0.line.id == focusedButtonLine.line.id }),
           let button = line.buttons.first(where: { $0.button.action == focusedButtonAction }),
           window?.firstResponder !== button {
            FocusRoute(.system, "Session Info rows changed: keep the focused row").moveKeyboard(in: window, to: button)
        } else if let focusedIdentity,
                  let focused = mountedLines.first(where: { $0.line.id == focusedIdentity }),
                  window?.firstResponder !== focused {
            FocusRoute(.system, "Session Info rows changed: keep the focused row").moveKeyboard(in: window, to: focused)
        }
        pendingItems = nil
        pendingInk = nil
        return true
    }

    func flushPending() {
        guard let pendingItems, let pendingInk else { return }
        _ = show(pendingItems, ink: pendingInk)
    }

    /// The scroll view moved or resized: realize the items now in view.
    func scrolled() {
        if placing { scrolledWhilePlacing = true; return }
        place()
    }

    func reveal(section: String) {
        guard let index = indexByKey[section], case .line = items[index], let scroll = enclosingScrollView else { return }
        scroll.contentView.scroll(to: NSPoint(x: 0, y: max(0, CGFloat(slots.tops[index]) - SessionInfoMetrics.rowHeight)))
        scroll.reflectScrolledClipView(scroll.contentView)
        guard let target = mounted[keys[index]] else { return }
        target.layer?.backgroundColor = ink.colors.hover.withAlphaComponent(0.8).cgColor
        revealTimer.schedule(after: .milliseconds(350)) { @MainActor [weak target] in
            target?.layer?.backgroundColor = nil
        }
    }

    /// The list's height at `width` with its current items, without moving a view: the panel hugs
    /// it (Leo, 2026-11-02: "It is taking this stupid space for no reason"). Mounted items are
    /// measured at `width`; the rest keep their slots, as they will until they are shown there.
    func height(forWidth width: CGFloat) -> CGFloat {
        if width == self.width, measuredWidth == width { return total }
        if let fit, fit.width == width { return fit.height }
        let inner = Self.inner(width)
        var height = total
        for (key, view) in mounted {
            guard let index = indexByKey[key], let measure = measure(view, inner: inner) else { continue }
            listWork.laidOut()
            height += Self.extent(items[index], height: measure) - CGFloat(slots.extents[index])
        }
        fit = (width, height)
        return height
    }

}

extension SessionInfoListView: VisibleRowsList {
    /// Line views alive: the realized rows, and a line kept for the keyboard, a drag or a menu.
    var rowViewsAlive: Int { mounted.count }
}

/// A hairline between the list's groups.
final class SessionInfoHairline: NSView {}
