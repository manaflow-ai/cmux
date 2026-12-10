@_implementationOnly import CCmuxLayoutReducerFFI
public import CoreGraphics

/// Which app window a drag point is over (pure, so the rule is tested
/// without windows). Only cmux content windows take drops. Every other
/// window at the point is looked through: Chromium page child windows (the
/// CEF fork orders them above the content), the overlay plane panel, the
/// drag ghost and app panels. So a drag over a web page resolves against
/// the window that hosts the page (tab-dnd, 2026-10-04). The rule is Rust
/// (cmux-layout-reducer `tab_drag_ghost::frontmost_window`).
public nonisolated struct TabDragWindowPick {
    public nonisolated init() {}
    public struct Candidate: Hashable, Sendable {
        public var frame: CGRect
        /// The content window's id; nil for any other window.
        public var controllerID: String?
        public var isVisible: Bool

        public init(frame: CGRect, controllerID: String?, isVisible: Bool = true) {
            self.frame = frame
            self.controllerID = controllerID
            self.isVisible = isVisible
        }
    }

    /// The frontmost content window containing `point`; `ordered` is
    /// front to back. Nil outside every content window.
    public static func frontmost(at point: CGPoint, in ordered: [Candidate]) -> String? {
        let raw = ordered.map {
            CmuxTabDragWindowCandidate(frame: CmuxTabDragRect($0.frame), is_content: $0.controllerID == nil ? 0 : 1,
                                       is_visible: $0.isVisible ? 1 : 0)
        }
        let index = raw.withUnsafeBufferPointer { cmux_tab_drag_window_pick(CmuxTabDragPoint(point), $0.baseAddress, $0.count) }
        return index >= 0 && Int(index) < ordered.count ? ordered[Int(index)].controllerID : nil
    }
}
