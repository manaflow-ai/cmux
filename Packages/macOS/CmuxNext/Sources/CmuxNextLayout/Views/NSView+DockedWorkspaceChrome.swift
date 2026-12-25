public import AppKit
import CmuxNextDesign
import QuartzCore

/// How a docked workspace's view looks and stacks in the window frame (plans/cmux-next/docked-workspace-DESIGN.md V1,
/// V2): a Floating dock floats above the stage with a rounded rim and a soft shadow; a dock held at a window edge
/// (Toggle Right Dock, cmux#74660) draws the same rounded hairline rim without the shadow; the stage draws plainly.
extension NSView {
    /// Gives this view the Floating look (`floating`), the edge dock's rim (`docked`), or neither. Idempotent: no
    /// layer write when nothing changes.
    public func applyDockedWorkspaceChrome(floating: Bool, docked: Bool = false) {
        wantsLayer = true
        guard let layer else { return }
        let rimmed = floating || docked
        let radius: CGFloat = rimmed ? Metrics.surfaceCornerRadius : 0
        if layer.cornerRadius != radius || (layer.shadowOpacity > 0) != floating {
            layer.cornerRadius = radius
            layer.cornerCurve = .continuous
            layer.borderWidth = 0 // the rim is `DockRimView`, in the theme's pane border color
            layer.shadowOpacity = floating ? 0.35 : 0
            layer.shadowRadius = floating ? 18 : 0
            layer.shadowOffset = CGSize(width: 0, height: -4)
            layer.shadowColor = NSColor.black.cgColor
            layer.masksToBounds = false
        }
        // DockRimView tracks host bounds changes so a floating panel keeps a rounded-rect shadowPath
        // and WindowServer never offscreen-rasterizes live 120Hz Metal/CEF subtrees for its shadow.
        DockRimView.place(in: self, shows: rimmed, floating: floating)
    }

    public func applyDockedWorkspaceChrome(workspace: String, in docks: WindowDocks) {
        let dock = docks.visible.first { $0.workspace == workspace }
        applyDockedWorkspaceChrome(floating: dock?.mode == .overlay, docked: dock.map { $0.mode != .overlay } ?? false)
    }

    /// Puts the subviews in `front` (Floating docks) above every other subview, without detaching any view
    /// (`sortSubviews` keeps terminal surfaces and page windows in the window). No reorder when already in order.
    public func stackFloatingDocks(front: Set<ObjectIdentifier>) {
        let ranks = subviews.enumerated().map { (front.contains(ObjectIdentifier($1)) ? 1 : 0) * 100_000 + $0 }
        guard ranks != ranks.sorted() else { return }
        let table = StackingTable(ranks: Dictionary(uniqueKeysWithValues: zip(subviews.map(ObjectIdentifier.init), ranks)))
        withExtendedLifetime(table) {
            sortSubviews(compareStacking, context: Unmanaged.passUnretained(table).toOpaque())
        }
    }
}

/// A dock's rim: the line around a docked or floating workspace, drawn in the theme's pane border color
/// (`Palette.paneBorder`, the color of the main panes' borders) at one device pixel, read in the dock's own theme
/// scope and again whenever the theme changes or the dock shows after being hidden. Clicks pass through it.
@MainActor
final class DockRimView: NSView {
    private static let identifier = NSUserInterfaceItemIdentifier("cmux.dock.rim")
    private var tracksShadow = false
    private var lastShadowKey: (size: CGSize, radius: CGFloat)?

    /// Adds the rim on top of `host` (or removes it), sized to `host`, and synchronizes `host.layer?.shadowPath`
    /// while `floating` is true.
    static func place(in host: NSView, shows: Bool, floating: Bool) {
        let rim = host.subviews.first { $0.identifier == identifier } as? DockRimView
        guard shows else {
            rim?.removeFromSuperview()
            if host.layer?.shadowPath != nil { host.layer?.shadowPath = nil }
            return
        }
        let view = rim ?? DockRimView(frame: host.bounds)
        if rim == nil {
            view.identifier = identifier
            view.autoresizingMask = [.width, .height]
            host.addSubview(view, positioned: .above, relativeTo: nil)
        } else if host.subviews.last !== view {
            host.addSubview(view, positioned: .above, relativeTo: nil)
        }
        if view.frame != host.bounds { view.frame = host.bounds }
        view.tracksShadow = floating
        view.applyTheme()
        view.syncHostShadowPath()
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerCurve = .continuous
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func setFrameSize(_ newSize: NSSize) { super.setFrameSize(newSize); syncHostShadowPath() }
    override func layout() { super.layout(); syncHostShadowPath() }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); applyTheme() }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); applyTheme(); syncHostShadowPath() }
    override func viewDidUnhide() { super.viewDidUnhide(); applyTheme(); syncHostShadowPath() }
    override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); applyTheme() }

    func applyTheme() {
        guard let layer else { return }
        layer.cornerRadius = Metrics.surfaceCornerRadius
        layer.borderWidth = 1 / max(1, window?.backingScaleFactor ?? 2)
        layer.borderColor = performWithTheme { Palette.paneBorder }.cgColor
    }

    func syncHostShadowPath() {
        guard let host = superview, let hostLayer = host.layer else { return }
        guard tracksShadow else {
            if hostLayer.shadowPath != nil { hostLayer.shadowPath = nil }
            lastShadowKey = nil
            return
        }
        let rect = CGRect(origin: .zero, size: host.bounds.size)
        guard rect.width > 0, rect.height > 0 else {
            if hostLayer.shadowPath != nil { hostLayer.shadowPath = nil }
            lastShadowKey = nil
            return
        }
        let radius = hostLayer.cornerRadius > 0 ? hostLayer.cornerRadius : Metrics.surfaceCornerRadius
        let corner = min(max(radius, 0), min(rect.width, rect.height) / 2)
        if let key = lastShadowKey, key.size == rect.size, key.radius == corner, hostLayer.shadowPath != nil {
            return
        }
        lastShadowKey = (rect.size, corner)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        hostLayer.shadowPath = CGPath(roundedRect: rect, cornerWidth: corner, cornerHeight: corner, transform: nil)
        CATransaction.commit()
    }
}
