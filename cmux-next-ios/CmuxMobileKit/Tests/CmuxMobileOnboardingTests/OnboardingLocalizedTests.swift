import Foundation
import Testing
@testable import CmuxMobileOnboarding

/// Sign-in and setup read in the phone's language. Before, the package had no catalog and its text
/// looked in the app's main bundle, which has none: a German phone's first screen read "Continue with
/// Google", "By continuing, you agree to the Terms and Privacy Policy.".
@Suite struct OnboardingLocalizedTests {
    private func german(_ key: String.LocalizationValue) -> String {
        OnboardingText.string(key, locale: Locale(identifier: "de"))
    }

    @Test func welcomeButtonsReadInThePhonesLanguage() {
        #expect(german("Continue with Google") == "Mit Google fortfahren")
        #expect(german("Continue with email") == "Mit E-Mail fortfahren")
    }

    @Test func setupReadsInThePhonesLanguage() {
        #expect(german("Connect your Mac") == "Verbinde deinen Mac")
        #expect(german("Choose what cmux can do") == "Wähle, was cmux darf")
    }

    /// The legal line keeps both links in every language.
    @Test func theLegalLineKeepsItsLinks() {
        let line = german("By continuing, you agree to the [Terms](https://cmux.com/terms-of-service) and [Privacy Policy](https://cmux.com/privacy-policy).")
        #expect(line.hasPrefix("Wenn du fortfährst"))
        #expect(line.contains("(https://cmux.com/terms-of-service)"))
        #expect(line.contains("(https://cmux.com/privacy-policy)"))
    }

    @Test func englishStaysTheSource() {
        #expect(OnboardingText.string("Continue with Google", locale: Locale(identifier: "en")) == "Continue with Google")
    }
}
