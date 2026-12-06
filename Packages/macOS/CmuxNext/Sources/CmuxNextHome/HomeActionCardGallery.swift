#if DEBUG
import MessagesLabHome

/// DEBUG ONLY: Debug > Action Card Gallery, the app's door to MessagesLab's ``HomeActionCardPlayground``
/// (the chat's dev build card in both looks and every state, light and dark).
@MainActor
public struct HomeActionCardGallery {
    public init() {}

    /// Shows the gallery; `variant` 1 (Card) or 2 (Button) sets the look the chat draws, `dark` one look.
    public func show(variant: Int?, dark: Bool?) {
        HomeActionCardPlayground.show(variant: variant, dark: dark)
    }
}
#endif
