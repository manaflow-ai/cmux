import AppKit

extension NSView {
    /// The hold of a container above that keeps this view unseen now (``PanePaintHold/keepsUnseen(_:)``).
    var paintHoldKeepingItUnseen: PanePaintHold? {
        sequence(first: self, next: { $0.superview }).dropFirst().lazy.compactMap { ($0 as? PaintHoldHosting)?.paintHold }.first { $0.keepsUnseen(self) }
    }
}
