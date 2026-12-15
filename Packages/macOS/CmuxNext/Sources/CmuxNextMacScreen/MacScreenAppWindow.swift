public import CoreGraphics
import Foundation

/// One window of the streamed Mac a viewer may show alone in the pane: the app pane (Leo, 2026-12-14: "im just
/// saying we could try embedding apps"). The host lists them in its answer (cmux.rd/1 `a=cmux-rd-window-offer:`);
/// picking one asks the host for that window instead of a display (`a=cmux-rd-window:`), and its input goes to the
/// window's app in the background, so the person's pointer and front app on that Mac stay theirs.
public struct MacScreenAppWindow: Equatable, Sendable, Identifiable {
    /// The window's CGWindowID on the streamed Mac.
    public var id: UInt32
    /// Its size in pixels.
    public var size: CGSize
    public var title: String

    public init(id: UInt32, size: CGSize, title: String) {
        self.id = id
        self.size = size
        self.title = title
    }

    /// `Title (W × H)` for the picker.
    var menuTitle: String {
        String(format: L.t("macScreen.toolbar.appWindow", "%@ (%d × %d)"), title, Int(size.width), Int(size.height))
    }
}
