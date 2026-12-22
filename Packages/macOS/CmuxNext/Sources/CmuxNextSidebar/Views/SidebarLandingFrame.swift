import AppKit

extension NSRect {
    /// Within half a point of `other` on every edge (a landing that needs no retarget, `SidebarListView+Drag`).
    func isSameFrame(as other: NSRect) -> Bool {
        abs(minX - other.minX) <= 0.5 && abs(minY - other.minY) <= 0.5 && abs(width - other.width) <= 0.5
            && abs(height - other.height) <= 0.5
    }
}
