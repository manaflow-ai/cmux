import Foundation
#if os(iOS)
import UIKit
#endif

/// The name of the local device also appears in background operations and
/// demo replies. The catalog's device variant is independent of window size,
/// including on a folded or unfolded iPhone Duo.
public enum CmuxMobileDevice {
    public static let name = String(localized: "mobile.device.name", defaultValue: "iPhone", bundle: .module)

    #if os(iOS)
    @MainActor public static var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }
    @MainActor public static var symbol: String { isPad ? "ipad" : "iphone" }
    #endif
}
