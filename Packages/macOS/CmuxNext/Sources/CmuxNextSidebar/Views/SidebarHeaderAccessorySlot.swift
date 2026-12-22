public import AppKit
import CmuxNextDesign

/// Optional compact header slot mounted right below the sidebar titlebar row (height 0 when nil or hidden).
///
/// Kept in its own file so `SidebarView` stays under its god-type budget and leaves the sidebar footer untouched.
@MainActor
final class SidebarHeaderAccessorySlot {
    var view: NSView?

    func set(_ next: NSView?, in host: NSView) {
        guard view !== next else { return }
        view?.removeFromSuperview()
        view = next
        if let next {
            next.translatesAutoresizingMaskIntoConstraints = true
            host.addSubview(next)
        }
        host.needsLayout = true
    }

    func layout(top: CGFloat, width: CGFloat) -> CGFloat {
        guard let view, !view.isHidden else { return 0 }
        let height = max(0, view.fittingSize.height)
        guard height > 0 else {
            view.frame = .zero
            return 0
        }
        view.frame = NSRect(x: 0, y: top, width: width, height: height)
        return height
    }
}

extension SidebarViewComponents {
    /// Optional compact header view rendered directly under the titlebar row (nil when off; height 0).
    public var headerAccessory: NSView? {
        get { headerAccessorySlot.view }
        set { headerAccessorySlot.set(newValue, in: self) }
    }
}
