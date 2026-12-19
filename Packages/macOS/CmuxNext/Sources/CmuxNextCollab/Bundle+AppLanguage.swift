import CmuxNextCompat
import Foundation

extension Bundle {
    /// This module's strings in the app's active language (`app.language`), so localized copy updates live.
    nonisolated static var localizedModule: Bundle { moduleResources.inAppLanguage }

    /// Resource bundle resolved once without relying on main-actor-isolated `Bundle.module` in Xcode 27.
    private nonisolated static let moduleResources = cmuxNextModuleResources(anchor: CollabModuleAnchor.self)
}

/// Anchor class compiled into `CmuxNextCollab` so `cmuxNextModuleResources` locates its bundle.
private nonisolated final class CollabModuleAnchor {}
