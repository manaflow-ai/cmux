#if os(iOS)
import SwiftUI

extension EnvironmentValues {
    /// The app's one top toast (``View/cmuxMobileToast(_:screen:)``), for a screen in a module that
    /// cannot reach the shell: setting it shows the toast where every other toast shows, and it
    /// replaces the one up, as any new toast does. Nil outside the shell (a preview, a lab host),
    /// where the screen shows the toast over itself with the same view.
    @Entry public var cmuxMobileToastSlot: Binding<CmuxMobileToast?>? = nil
}
#endif
