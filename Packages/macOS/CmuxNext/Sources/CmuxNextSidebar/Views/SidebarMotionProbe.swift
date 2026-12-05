public import CoreGraphics
import AppKit
import CmuxNextWakeups
import QuartzCore

/// One display frame of the sidebar as the render server shows it, for
/// `debug.sidebar_rows {"motion": "start"|"stop"}` (sidebar-v2 drag feel
/// proof): every realized list row's and block item's presented frame
/// (list coordinates), the lifted card's presented frame and the scroll
/// offset. A frame check finds a jump (a non-dragged view that moves more
/// than its spring can in one frame) and a gap that does not open
/// continuously, without pixel analysis.
public struct SidebarMotionFrame: Sendable {
    public var time: CFTimeInterval
    public var scrollY: CGFloat
    public var lift: CGRect?
    /// Row key (or `item:<id>` for a block item) -> presented frame.
    public var views: [String: CGRect]
    /// Presented opacity by the same keys (a hidden or fading view is not a pop).
    public var opacity: [String: Float]
    /// The row view object by the same keys (its `ObjectIdentifier` bits): a key whose value changes between
    /// frames got a new view (a rebuilt row), and a fading row's id is its leaving view.
    public var identity: [String: UInt]
    /// The display link's vsync time of this tick (`FrameTick.timestamp`), the time it shows
    /// (`FrameTick.targetTimestamp`) and the display's refresh period (nil for a synthesized, stalled frame).
    public var linkTimestamp: CFTimeInterval
    public var targetTimestamp: CFTimeInterval
    public var refreshInterval: Double?
    /// The row view that draws the selection (`showsSelection`: its own layer's fill) and that view's
    /// presented frame in list coordinates, the selection highlight as shown; nil when no row draws it.
    public var selectedKey: String?
    public var selection: CGRect?
    /// Device pixels per point of the list's window (`backingScaleFactor`).
    public var scale: CGFloat
    /// Main-thread milliseconds the list spent in its last drag update (0 when none).
    public var dragWorkMs: Double
    /// The list's model structure (`SidebarModel.sectionsRevision`): a change marks a drop's optimistic model or its echo.
    public var revision: UInt64
    /// A dropped drag still shows its look (`SidebarListView.settling`).
    public var settling: Bool
    /// The keys whose row is closing its slot this frame (`SidebarRowView.closingEnd`: it left the list and
    /// `RowMotion` shrinks it to its run top and fades it): their `views` entry is the closing view, so a film
    /// sees a removed row shrink instead of vanish at the change.
    public var closing: [String] = []
}

/// Samples the list once per display frame while on. Off by default; one
/// frame client of the list's window, active only between start and stop.
@MainActor
final class SidebarMotionProbe {
    private weak var list: SidebarListView?
    private(set) var frames: [SidebarMotionFrame] = []
    static let capacity = 4000
    private var client: FrameClient?
    init(list: SidebarListView) {
        self.list = list
        // Stamped when the presentation is read (`presented` evaluates the springs now), not at the display
        // link's last vsync: the main thread runs the tick late by a varying delay, and a vsync stamp turned a
        // spring's steady motion into false 8-11 pt "jumps" between late and early samples (ptr8 scenario 3).
        client = FrameClient(owner: "Sidebar.motionProbe", view: list) { [weak self] tick in self?.sample(CACurrentMediaTime(), tick) ?? false }
    }

    func start() {
        frames.removeAll()
        client?.activate()
    }

    func stop() -> [SidebarMotionFrame] {
        client?.deactivate()
        defer { frames.removeAll(); names.removeAll() }
        return frames
    }

    /// Each row key's report name, made once per key: `String(describing:)` of an enum with payloads reflects
    /// (`Mirror`), and four calls per row per frame were most of the probe's main-thread time (Time Profiler,
    /// a fleet host at 120 Hz: 400-720 ms of `String(describing:)` over 5 sidebar row presses, SIDEBAR ROWS STATUS 15277).
    private var names: [SidebarRowKey: String] = [:]

    private func name(of key: SidebarRowKey) -> String {
        if let name = names[key] { return name }
        let name = String(describing: key)
        names[key] = name
        return name
    }

    private func sample(_ time: CFTimeInterval, _ tick: FrameTick) -> Bool {
        guard let list, frames.count < Self.capacity else { return false }
        var views: [String: CGRect] = [:]
        var opacity: [String: Float] = [:]
        var identity: [String: UInt] = [:]
        var selected: (key: String, frame: CGRect)?
        let fading = list.fadingRows.values.map { (key: $0.key, view: $0) }
        // A row RowMotion closes leaves `rowViews` at the change and stays a subview until its close ends.
        let closingViews = list.subviews.compactMap { $0 as? SidebarRowView }.filter { $0.closingEnd != nil && !$0.isHidden }
        let closing = closingViews.map { (key: $0.key, view: $0) }
        // A key listed again (a reopen) shows its live row: only keys with no live row are closing.
        let closingKeys = closing.filter { list.rowViews[$0.key] == nil }.map { name(of: $0.key) }
        for (key, view) in closing + fading + list.rowViews.map({ (key: $0.key, view: $0.value) }) { // a live row wins over a fading or closing one
            let name = name(of: key)
            let shown = Self.presented(view)
            views[name] = shown
            opacity[name] = view.layer?.presentation()?.opacity ?? Float(view.alphaValue)
            identity[name] = UInt(bitPattern: ObjectIdentifier(view).hashValue)
            if view.showsSelection { selected = (name, shown) } // a live row wins
            guard let block = view as? SidebarBlockRowView else { continue }
            let origin = Self.presented(view).origin
            for (id, item) in block.region.itemViews where !id.isTransient {
                views["item:" + id.rawValue] = Self.presented(item).offsetBy(dx: origin.x, dy: origin.y)
                opacity["item:" + id.rawValue] = item.layer?.presentation()?.opacity ?? Float(item.alphaValue)
            }
        }
        let lift = list.drag?.lift ?? list.settling?.drag.lift ?? list.landing.flatMap { $0.lift.superview == nil ? nil : $0.lift }
        frames.append(SidebarMotionFrame(time: time, scrollY: list.enclosingScrollView?.contentView.bounds.minY ?? 0,
                                         lift: lift.map(Self.presented), views: views, opacity: opacity, identity: identity,
                                         linkTimestamp: tick.timestamp, targetTimestamp: tick.targetTimestamp,
                                         refreshInterval: tick.refreshInterval, selectedKey: selected?.key, selection: selected?.frame,
                                         scale: list.window?.backingScaleFactor ?? 1, dragWorkMs: list.lastDragWorkMs,
                                         revision: list.model.sectionsRevision, settling: list.settling != nil,
                                         closing: closingKeys))
        return true
    }

    /// The view's frame as the render server draws it now (mid-animation).
    private static func presented(_ view: NSView) -> CGRect {
        guard let layer = view.layer, let shown = layer.presentation() else { return view.frame }
        return CGRect(x: shown.position.x - shown.bounds.width * shown.anchorPoint.x,
                      y: shown.position.y - shown.bounds.height * shown.anchorPoint.y,
                      width: shown.bounds.width, height: shown.bounds.height)
    }
}
