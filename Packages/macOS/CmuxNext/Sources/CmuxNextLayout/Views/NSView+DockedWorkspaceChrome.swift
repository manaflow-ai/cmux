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
        let radius: CGFloat = rimmed ? Metrics.surfaceCornerRadius : 0
        guard layer.cornerRadius != radius || (layer.shadowOpacity > 0) != floating || (layer.borderWidth > 0) != rimmed else { return }
        layer.cornerRadius = radius
        layer.cornerCurve = .continuous
        layer.borderWidth = rimmed ? 1 : 0
        layer.borderColor = rimmed ? NSColor.separatorColor.cgColor : nil
        layer.shadowOpacity = floating ? 0.35 : 0
        layer.shadowRadius = floating ? 18 : 0
        layer.shadowOffset = CGSize(width: 0, height: -4)
        layer.shadowColor = NSColor.black.cgColor
        layer.masksToBounds = false
    }

    /// The chrome of `workspace`'s view in a frame of `docks`: Floating for an overlay dock, the rim for a dock held
    /// at an edge, plain for the stage and the workspaces shown beside it.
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
