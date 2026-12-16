import Foundation

extension String.LocalizationValue {
    /// The text looked up in this package's own catalog. A title written as a string literal used to
    /// become a `LocalizedStringResource` or `LocalizedStringKey` that looks in the app's main bundle,
    /// which has no catalog, so every Settings title stayed English on a translated phone. A key the
    /// catalog lacks still reads as its English key, as before.
    var settingsText: String { settingsText(locale: .current) }

    func settingsText(locale: Locale) -> String {
        String(localized: LocalizedStringResource(self, locale: locale, bundle: .atURL(Bundle.module.bundleURL)))
    }
}
