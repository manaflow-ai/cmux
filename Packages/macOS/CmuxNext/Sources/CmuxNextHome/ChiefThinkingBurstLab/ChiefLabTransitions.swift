import SwiftUI

/// A bubble arriving: already visible on its first frame, it settles the last few points.
struct LabEntrance: ViewModifier {
    let progress: CGFloat
    let anchor: UnitPoint
    let startOpacity: Double

    func body(content: Content) -> some View {
        content
            .scaleEffect(0.95 + 0.05 * progress, anchor: anchor)
            .offset(y: 9 * (1 - progress))
            .opacity(startOpacity + (1 - startOpacity) * progress)
    }
}

extension AnyTransition {
    /// The person's bubble: on screen in the frame of the Enter key, never from nothing.
    static var labSend: AnyTransition {
        .asymmetric(
            insertion: .modifier(
                active: LabEntrance(progress: 0, anchor: .bottomTrailing, startOpacity: 0.45),
                identity: LabEntrance(progress: 1, anchor: .bottomTrailing, startOpacity: 0.45)
            ),
            removal: .opacity
        )
    }

    static var labReply: AnyTransition {
        .asymmetric(
            insertion: .modifier(
                active: LabEntrance(progress: 0, anchor: .bottomLeading, startOpacity: 0),
                identity: LabEntrance(progress: 1, anchor: .bottomLeading, startOpacity: 0)
            ),
            removal: .opacity
        )
    }

    static var labLive: AnyTransition {
        .asymmetric(insertion: .opacity.combined(with: .offset(y: 6)), removal: .opacity)
    }

    /// A status line changing in place: the new line rolls up into it.
    static var labRoll: AnyTransition {
        .asymmetric(
            insertion: .offset(y: 8).combined(with: .opacity),
            removal: .offset(y: -8).combined(with: .opacity)
        )
    }
}
