#if os(iOS)
import SwiftUI
import UIKit

/// Which of the app's two layouts a window gets, from its size classes alone. Apple: lay out by
/// size class, never by device, idiom, screen size or orientation ("Preparing your app for iPhone
/// Duo"; iPhone Mirroring resizes iPhone apps to regular size classes too).
///
/// - `phone`: one column, pages pushed over their list. Every iPhone screen in either
///   orientation (regular × compact at most), iPhone Duo's cover display (compact × regular, or
///   compact × compact turned), a half of its inner display in Split View and compact iPad windows.
/// - `wide`: regular width and regular height on iPad or iPhone Duo's inner display in either orientation.
///   A list sits beside its detail, as the Mac's sidebar does, and the app turns freely.
///
/// An iPhone turned to landscape never gets `wide`, so the iPhone layout does not change when a
/// Mac's screen turns the phone.
public enum CmuxMobileLayoutClass: Sendable, Equatable {
    case phone
    case wide

    public init(horizontal: UserInterfaceSizeClass?, vertical: UserInterfaceSizeClass?) {
        self = horizontal == .regular && vertical == .regular ? .wide : .phone
    }

    public init(horizontal: UIUserInterfaceSizeClass, vertical: UIUserInterfaceSizeClass) {
        self = horizontal == .regular && vertical == .regular ? .wide : .phone
    }

    /// A trait collection's (a window's, or its scene's).
    public init(_ traits: UITraitCollection) {
        self.init(horizontal: traits.horizontalSizeClass, vertical: traits.verticalSizeClass)
    }
}

/// The device named in local actions. Unlike the layout class this stays the same when
/// the window narrows on iPad or the user opens an iPhone Duo.
@MainActor
public enum CmuxMobileDevice {
    public static var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }
    public nonisolated static let name = String(localized: "mobile.device.name", defaultValue: "iPhone", bundle: .module)
    public static var symbol: String { isPad ? "ipad" : "iphone" }
}

extension EnvironmentValues {
    /// This view's layout class, from its size classes (``CmuxMobileLayoutClass``).
    public var cmuxMobileLayoutClass: CmuxMobileLayoutClass {
        CmuxMobileLayoutClass(horizontal: horizontalSizeClass, vertical: verticalSizeClass)
    }
}
#endif
