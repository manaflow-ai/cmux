#if os(iOS)
import SwiftUI

extension EnvironmentValues {
    /// The shell has asked for the root tab bar to be hidden on this tab (a screen is pushed on it): the
    /// bar leaves a main-queue turn or a frame later, and the bottom safe area follows it. A screen that
    /// knows can lay out for the bottom it will rest at. Set by the shell (`TabBarVisibility`) only
    /// under `devswitch.tabs.pageInsets` `placed`; false otherwise.
    @Entry public var cmuxRootTabBarHidden: Bool = false
}
#endif
