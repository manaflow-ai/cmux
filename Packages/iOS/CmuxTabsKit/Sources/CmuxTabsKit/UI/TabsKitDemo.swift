#if os(iOS) && DEBUG
import Foundation

/// DEBUG choreography for simulator recordings (the app's `-cmux-mobile-demo` scenes): nothing taps
/// the screen there, so a scene posts `tabMenu` to open the active chip's drawer (`TabDrawer`) the
/// way a tap does (`userInfo[openKey] = false` closes it).
public struct TabsKitDemo {
    public init() {}
    public static let tabMenu = Notification.Name("CmuxTabsKit.demo.tabMenu")
    public static let openKey = "open"
}
#endif
