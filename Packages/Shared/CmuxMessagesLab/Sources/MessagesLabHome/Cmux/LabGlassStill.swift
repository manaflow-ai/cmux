import AppKit
import ObjectiveC

// cmux: Home's Liquid Glass that keeps its private SwiftUI graph from rendering again for a change of the window's
// geometry that leaves the glass where it was (LabGlass.surface() and container() make these on macOS 26 and newer;
// README, Blocker patches).
//
// A system glass view and a glass container each draw from a SwiftUI graph in a hosting view inside them. That host
// hears every `geometryInWindowDidChange` AppKit walks through the window (a window resize, a move of any ancestor) and
// renders its graph again in the window's next layout pass, also when the glass kept its place and size. A glass inside
// a container also asks the container for a layout pass from its `renewGState`, which the same walk calls, so the
// container laid out and rendered its graph too. In a window drag that was every compose bar container in the window at
// every step (try4 census on the other Mac, 2026-11-30: 4.3 compose bar containers and their graph hosts a step at an
// unchanged size, out of Home's 7 glass graphs in GlassPanelView and these).

/// A system glass surface (LabGlass.surface()) that keeps its graph host, and the glass container it is in, from
/// rendering again for a window geometry change that leaves this glass where it was.
@available(macOS 26, *)
final class LabStillGlassView: NSGlassEffectView {
    private var stillGeometry = GlassHostGeometryGate()
    /// True while AppKit's geometry walk is in this glass and the glass kept its place, size and backing scale.
    private var stillInWalk = false

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow !== window { stillGeometry.forget() }
        super.viewWillMove(toWindow: newWindow)
    }

    /// AppKit's private geometry handler: the gate decides for this glass's graph host first, then AppKit's own handler
    /// runs. It calls `renewGState`, below.
    @objc(geometryInWindowDidChange)
    func geometryInWindowDidChange() {
        stillInWalk = stillGeometry.windowGeometryChanged(self)
        defer { stillInWalk = false }
        LabGlassGeometry.geometryChanged(self, as: NSGlassEffectView.self)
    }

    /// The glass's own `renewGState` asks its container for a layout pass; for a glass that kept its place, size and
    /// scale in this walk only NSView's runs: the container lays out and renders nothing new for it. Any other call
    /// (outside a walk, or a glass that moved) is the glass's own.
    override func renewGState() {
        guard stillInWalk, let plain = LabGlassGeometry.plainRenewGState else { return super.renewGState() }
        plain(self, #selector(NSView.renewGState))
    }

    override func willRemoveSubview(_ subview: NSView) {
        stillGeometry.willRemove(subview)
        super.willRemoveSubview(subview)
    }
}

/// A system glass container (LabGlass.container()) whose graph host hears a window geometry change only when the
/// container's place, size or backing scale changed.
@available(macOS 26, *)
final class LabStillGlassContainerView: NSGlassEffectContainerView {
    private var stillGeometry = GlassHostGeometryGate()

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow !== window { stillGeometry.forget() }
        super.viewWillMove(toWindow: newWindow)
    }

    @objc(geometryInWindowDidChange)
    func geometryInWindowDidChange() {
        stillGeometry.windowGeometryChanged(self)
        LabGlassGeometry.geometryChanged(self, as: NSGlassEffectContainerView.self)
    }

    override func willRemoveSubview(_ subview: NSView) {
        stillGeometry.willRemove(subview)
        super.willRemoveSubview(subview)
    }
}

/// AppKit's handlers the still glass calls past its own overrides.
@MainActor
enum LabGlassGeometry {
    private typealias Method = @convention(c) (NSView, Selector) -> Void

    static let geometrySelector = NSSelectorFromString("geometryInWindowDidChange") // crash-allow: AppKit private selector, called only when the class implements it (geometryChanged(_:as:))

    /// `view`'s superclass handler of a geometry change (`superclass`'s implementation), when AppKit has one.
    static func geometryChanged(_ view: NSView, as superclass: AnyClass) {
        guard NSView.instancesRespond(to: geometrySelector),
              let imp = class_getMethodImplementation(superclass, geometrySelector) else { return }
        unsafeBitCast(imp, to: Method.self)(view, geometrySelector)
    }

    /// NSView's own `renewGState`, past NSGlassEffectView's.
    fileprivate static let plainRenewGState: (@convention(c) (NSView, Selector) -> Void)? = {
        class_getMethodImplementation(NSView.self, #selector(NSView.renewGState)).map { unsafeBitCast($0, to: Method.self) }
    }()
}

/// Keeps a Liquid Glass view's private SwiftUI graph from rendering again for a change of the window's geometry that
/// leaves the glass where it was (CmuxNextDesign's GlassPanelView keeps its own copy; MessagesLabHome does not depend on
/// it).
///
/// The glass hears the walk before its subviews do, so it decides for its host in the same walk: when its place in the
/// window (from the content view's top-left corner), its size and its window's backing scale are what the host last
/// heard, it switches the host's geometry notifications off (AppKit's `disableGeometryInWindowDidChangeNotification`);
/// any other change switches them back on before the walk reaches the host, which then hears it as before. A glass laid
/// over the same place renders the same pixels: its layer tree after the skipped renders equals the tree before.
///
/// The switch is AppKit's own count, which aborts below zero: the host is switched off only while that count is one,
/// once, and back on exactly once, before the glass leaves its window or the host leaves the glass. Without the count
/// or the selectors (another macOS), nothing is switched and the host hears everything, as before.
@MainActor
struct GlassHostGeometryGate {
    /// What the host last heard: the glass's rect in its window, top-left based, and the window's backing scale.
    private struct Heard: Equatable {
        let place: CGRect
        let scale: CGFloat
    }

    private var heard: Heard?
    /// The host while its notifications are off.
    private weak var muted: NSView?

    /// The glass heard a change of its window's geometry, before its subviews: switches its host off when nothing the
    /// host knows changed, on otherwise. True when the glass kept its place, size and scale.
    @discardableResult
    mutating func windowGeometryChanged(_ glass: NSView) -> Bool {
        let now = Self.heard(glass)
        if let now, now == heard {
            mute(Self.host(of: glass))
            return true
        }
        heard = now
        unmute()
        return false
    }

    /// The glass moves to another window (or out of one): the host hears the next change, whatever it is.
    mutating func forget() {
        heard = nil
        unmute()
    }

    /// `subview` leaves the glass: if it is the switched-off host, it is switched back on first.
    mutating func willRemove(_ subview: NSView) {
        if subview === muted { unmute() }
    }

    private mutating func mute(_ host: NSView?) {
        guard muted == nil, let host, Self.notificationCount(host) == 1, let off = Self.implementation(Self.disable, host),
              Self.implementation(Self.enable, host) != nil else { return }
        off(host, Self.disable)
        muted = host
    }

    private mutating func unmute() {
        guard let host = muted else { return }
        muted = nil
        Self.implementation(Self.enable, host)?(host, Self.enable)
    }

    private static func heard(_ glass: NSView) -> Heard? {
        guard let window = glass.window, let content = window.contentView else { return nil }
        var place = content.convert(glass.bounds, from: glass)
        if !content.isFlipped { place.origin.y = content.bounds.height - place.maxY }
        return Heard(place: place, scale: window.backingScaleFactor)
    }

    /// The glass's SwiftUI hosting view (a private AppKit class), nil when the glass has none.
    private static func host(of glass: NSView) -> NSView? {
        glass.subviews.first { NSStringFromClass(type(of: $0)).contains("HostingView") }
    }

    private static let disable = NSSelectorFromString("disableGeometryInWindowDidChangeNotification") // crash-allow: AppKit private selector, called only when NSView implements it (implementation(_:_:))
    private static let enable = NSSelectorFromString("enableGeometryInWindowDidChangeNotification") // crash-allow: AppKit private selector, called only when NSView implements it (implementation(_:_:))

    private typealias Method = @convention(c) (NSView, Selector) -> Void

    private static func implementation(_ selector: Selector, _ view: NSView) -> Method? {
        guard NSView.instancesRespond(to: selector), let imp = class_getMethodImplementation(type(of: view), selector) else { return nil }
        return unsafeBitCast(imp, to: Method.self)
    }

    /// AppKit's count of a view's geometry notifications (`_needsGeometryInWindowDidChangeNotificationCount`, an
    /// unsigned 32-bit ivar of NSView), or nil when NSView has no such ivar of that type.
    private static let countOffset: Int? = {
        guard let ivar = class_getInstanceVariable(NSView.self, "_needsGeometryInWindowDidChangeNotificationCount"),
              let encoding = ivar_getTypeEncoding(ivar), String(cString: encoding) == "I" else { return nil }
        return ivar_getOffset(ivar)
    }()

    private static func notificationCount(_ view: NSView) -> UInt32? {
        guard let countOffset else { return nil }
        return (Unmanaged.passUnretained(view).toOpaque() + countOffset).load(as: UInt32.self)
    }
}
