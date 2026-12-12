public import AppKit
import CmuxNextDesign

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
        DockRimView.place(in: self, shows: rimmed)
        let radius: CGFloat = rimmed ? Metrics.surfaceCornerRadius : 0
        guard layer.cornerRadius != radius || (layer.shadowOpacity > 0) != floating else { return }
        layer.cornerRadius = radius
        layer.cornerCurve = .continuous
        layer.borderWidth = 0 // the rim is `DockRimView`, in the theme's pane border color
        layer.shadowOpacity = floating ? 0.35 : 0
        layer.shadowRadius = floating ? 18 : 0
        layer.shadowOffset = CGSize(width: 0, height: -4)
        layer.shadowColor = NSColor.black.cgColor
        layer.masksToBounds = false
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

    /// Adds the rim on top of `host` (or removes it), sized to `host`.
    static func place(in host: NSView, shows: Bool) {
        let rim = host.subviews.first { $0.identifier == identifier } as? DockRimView
        guard shows else { rim?.removeFromSuperview(); return }
        let view = rim ?? DockRimView(frame: host.bounds)
        if rim == nil {
            view.identifier = identifier
            view.autoresizingMask = [.width, .height]
            host.addSubview(view, positioned: .above, relativeTo: nil)
        } else if host.subviews.last !== view {
            host.addSubview(view, positioned: .above, relativeTo: nil)
        }
        view.applyTheme()
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerCurve = .continuous
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); applyTheme() }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); applyTheme() }
    override func viewDidUnhide() { super.viewDidUnhide(); applyTheme() }
    override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); applyTheme() }

    func applyTheme() {
        guard let layer else { return }
        layer.cornerRadius = Metrics.surfaceCornerRadius
        layer.borderWidth = 1 / max(1, window?.backingScaleFactor ?? 2)
        layer.borderColor = performWithTheme { Palette.paneBorder }.cgColor
    }
}
