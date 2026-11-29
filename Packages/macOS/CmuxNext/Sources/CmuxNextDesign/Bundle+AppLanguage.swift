import CmuxNextCompat
import Foundation

extension Bundle {
    /// This module's strings in the app's language (``AppLanguage``), so text switches live.
    nonisolated static var localizedModule: Bundle { moduleResources.inAppLanguage }

    /// Not `Bundle.module`: see ``Foundation/Bundle/cmuxNextModuleResources(anchor:)``.
    private nonisolated static let moduleResources = cmuxNextModuleResources(anchor: LocalizedModuleAnchor.self)
}

/// Names this module's resource bundle.
private nonisolated final class LocalizedModuleAnchor {}
