import Foundation

extension LocalizedStringResource {
    /// The text looked up in this package's own catalog. A `LocalizedStringResource` from a string literal
    /// looks in the app's main bundle, which has no catalog, so every Settings title stayed English on a
    /// translated phone. A key the catalog lacks still reads as its English key, as before.
    var settingsText: String {
        var resource = self
        resource.bundle = .atURL(Bundle.module.bundleURL)
        return String(localized: resource)
    }
}
