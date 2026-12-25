#if os(iOS)
import SwiftUI
import UIKit

extension View {
    /// Calls `action` with the room UIKit keeps for the window's top-leading corner over this view:
    /// how far past the safe area's leading edge content starts once the safe area adapts to that
    /// corner (`UIView.LayoutRegion.safeArea(cornerAdaptation: .horizontal)`, iOS 26).
    ///
    /// SwiftUI reports the corner's box (`GeometryProxy.containerCornerInsets`); UIKit says how far
    /// in a control has to start to clear what is in it. iPad's window controls take about the whole
    /// box (66 pt on an iPad Air 11-inch). iPhone Duo's inner display reports its rounded screen
    /// corner, 55 x 55 pt, and UIKit keeps 16 pt for it. `LeadingCornerRoom.cornerToClear` turns the
    /// two into the corner a row clears.
    public func onLeadingCornerRoomChange(_ action: @escaping (CGFloat) -> Void) -> some View {
        background { LeadingCornerRoomProbe(axis: .horizontal, action: action) }
    }

    /// Calls `action` with the room UIKit keeps above content in this view for the window's top
    /// corners: how far below the safe area's top edge content starts once the safe area adapts to
    /// them vertically (`UIView.LayoutRegion.safeArea(cornerAdaptation: .vertical)`, iOS 26). Zero
    /// under a status bar, which already clears them; 16 pt on iPhone Duo's inner display in
    /// landscape, whose status bar is in the side strip and whose window's top is 0.
    public func onTopCornerRoomChange(_ action: @escaping (CGFloat) -> Void) -> some View {
        background { LeadingCornerRoomProbe(axis: .vertical, action: action) }
    }
}

/// The room UIKit keeps for the window's top-leading corner (`onLeadingCornerRoomChange`), and
/// the part of SwiftUI's corner a row has to clear with it.
public struct LeadingCornerRoom {
    public init() {}
    /// The corner a row whose first control starts `sideInset` from the leading edge clears: all of
    /// SwiftUI's corner (`GeometryProxy.containerCornerInsets.topLeading`) when UIKit keeps content
    /// further from it than `sideInset` (`room`), else none. iPad's window controls take more than
    /// a side inset, so the row starts past them, as a navigation bar's items do. iPhone Duo's inner
    /// display reports its rounded screen corner, which UIKit clears with 16 pt: a 20 pt side inset
    /// already does, so the row keeps its iPhone place, as Safari's and Settings' bars do there.
    /// Nil (not read yet) clears none.
    public static func cornerToClear(_ corner: CGSize, room: CGFloat?, sideInset: CGFloat) -> CGSize {
        guard let room, room > sideInset else { return .zero }
        return corner
    }
}

/// An empty UIKit view over its SwiftUI view's frame that reads the corner-adapted safe area.
private struct LeadingCornerRoomProbe: UIViewRepresentable {
    let axis: Axis
    let action: (CGFloat) -> Void

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        view.axis = axis
        view.action = action
        return view
    }

    func updateUIView(_ view: ProbeView, context: Context) {
        view.action = action
    }

    final class ProbeView: UIView {
        var axis: Axis = .horizontal
        var action: ((CGFloat) -> Void)?
        private var reported: CGFloat?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            report()
        }

        override func safeAreaInsetsDidChange() {
            super.safeAreaInsetsDidChange()
            report()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            report()
        }

        private func report() {
            guard window != nil else { return }
            let room: CGFloat
            switch axis {
            case .horizontal:
                let plain = effectiveUserInterfaceLayoutDirection == .rightToLeft ? safeAreaInsets.right : safeAreaInsets.left
                if #available(iOS 26, *) {
                    room = max(0, directionalEdgeInsets(for: .safeArea(cornerAdaptation: .horizontal)).leading - plain)
                } else {
                    room = 0
                }
            case .vertical:
                if #available(iOS 26, *) {
                    room = max(0, directionalEdgeInsets(for: .safeArea(cornerAdaptation: .vertical)).top - safeAreaInsets.top)
                } else {
                    room = 0
                }
            }
            guard room != reported else { return }
            reported = room
            action?(room)
        }
    }
}
#endif
