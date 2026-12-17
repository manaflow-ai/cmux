import Foundation

/// This package's copy in a language other than the phone's, read from its own catalog
/// (`Resources/Localizable.xcstrings`). The screens use `String(localized:bundle: .module)`; tests
/// use this to check a language without changing the process's locale.
enum OnboardingText {
    static func string(_ key: String.LocalizationValue, locale: Locale) -> String {
        String(localized: LocalizedStringResource(key, locale: locale, bundle: .atURL(Bundle.module.bundleURL)))
    }
}
