public import Foundation
#if canImport(ObjectiveC)
internal import ObjectiveC
#endif

private final class HomeRenderLocalizationKey {}

/// CmuxHomeRender's string bundle: defaults to this package's own `Bundle.module`, and a host
/// that switches `app.language` or downloads language packs on first use hands ``useStrings(_:)``
/// its resolved `.lproj` bundle (`HomeRenderLocalization.packageStrings.inAppLanguage`).
public struct HomeRenderLocalization {
    public init() {}
    #if canImport(ObjectiveC)
    private static var associationKey: UnsafeRawPointer {
        unsafeBitCast(HomeRenderLocalizationKey.self as Any.Type, to: UnsafeRawPointer.self)
    }
    #endif

    /// This package's own resource bundle (`CmuxHomeRender_CmuxHomeRender.bundle`).
    public static var packageStrings: Bundle { .module }

    /// The active string bundle for every `CmuxHomeRender` localized string.
    public static var bundle: Bundle {
        #if canImport(ObjectiveC)
        (objc_getAssociatedObject(Bundle.module, associationKey) as? Bundle) ?? .module
        #else
        .module
        #endif
    }

    /// Switches every `CmuxHomeRender` string read to `bundle`.
    public static func useStrings(_ bundle: Bundle) {
        #if canImport(ObjectiveC)
        objc_setAssociatedObject(
            Bundle.module,
            associationKey,
            bundle === Bundle.module ? nil : bundle,
            .OBJC_ASSOCIATION_RETAIN
        )
        #endif
    }
}
