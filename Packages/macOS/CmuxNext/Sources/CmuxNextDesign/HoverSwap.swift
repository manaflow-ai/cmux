public import AppKit

/// The one hover-swap rule for every row, tab and tile with hover actions (Leo 2026-11-22: "the dot shouldnt show up
/// when i hover; the cross should be there instead. liekwise with the other icons"; 2026-11-22 00:23: "in all cases,
/// the hovered buttons should just replace the other ones").
///
/// A view that swaps marks for actions tags its parts once: its hover actions (✕, ⋮, pin) as ``Role/action`` and the
/// marks those actions replace (unread dot, spinner, error mark, counts) as ``Role/mark``. Two rules follow:
///
/// 1. While any action of a swap group draws, no mark of that group draws (``violations(in:)`` checks it on a live
///    view tree, so a test or a gallery capture fails the moment a dot and a ✕ are both on screen).
/// 2. Anything may hide a mark (``hide(_:)``); only the view's layout, which knows whether an action shows, makes a
///    mark visible again. A display pass, a glow, a badge update or a theme change that set a mark back to full
///    opacity is what drew the blue dot under the ✕ in the 2026-11-22 NIGHTLY.
///
/// Marks a person points at (a usage warning with a tooltip, an audio button, a pull request chip that moves beside
/// the actions) are not tagged: they keep their place by design.
@MainActor
public final class HoverSwap {
    public init() {}
    public enum Role: Int {
        /// A hover action: the close ✕, the more ⋮, the pin.
        case action
        /// A status mark an action replaces: unread dot or count, spinner, error mark, task count.
        case mark
    }

    private var roles: [ObjectIdentifier: Role] = [:]
    private var groups = Set<ObjectIdentifier>()

    /// Tags `views` with `role` inside the swap group `group` (the row, tab or tile that owns them); nil untags.
    public func tag(_ views: [NSView?], _ role: Role?, in group: NSView) {
        for case let view? in views {
            let id = ObjectIdentifier(view)
            if let role {
                roles[id] = role
            } else {
                roles.removeValue(forKey: id)
            }
        }
        groups.insert(ObjectIdentifier(group))
    }

    /// Hides `marks` at once (no fade): always safe under the rule. Never use it to show one.
    public func hide(_ marks: [NSView]) {
        for mark in marks where mark.alphaValue != 0 {
            mark.alphaValue = 0
            mark.layer?.removeAnimation(forKey: "opacity")
        }
    }

    // Test support reads these through @testable import. They stay instance-owned so a row can never inspect another
    // row's tags, and no production checker or global associated-object state ships in the app.
    internal func role(of view: NSView) -> Role? { roles[ObjectIdentifier(view)] }
    internal func isGroup(_ view: NSView) -> Bool { groups.contains(ObjectIdentifier(view)) }
}
