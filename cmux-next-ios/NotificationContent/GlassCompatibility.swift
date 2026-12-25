#if os(iOS)
import SwiftUI

extension View {
    @ViewBuilder
    func notificationGlassEffect<S: Shape>(interactive: Bool = false, in shape: S) -> some View {
        if #available(iOS 26, *) {
            self.glassEffect(interactive ? .regular.interactive() : .regular, in: shape)
        } else {
            self
                .background(.thinMaterial, in: shape)
                .overlay(shape.stroke(Color.white.opacity(0.12), lineWidth: 0.5))
        }
    }
}
#endif
