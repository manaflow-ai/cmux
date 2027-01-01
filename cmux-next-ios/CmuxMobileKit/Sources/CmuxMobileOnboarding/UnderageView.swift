#if os(iOS)
import CmuxMobileDesign
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// The whole app for a person whose shared age range is under 18 (docs/AGE-RANGE.md): why, and Check Again.
///
/// It never says how or where to change the range: Civil Code 1798.501(d)(1)(B), "shall not prompt the user to change
/// the user's age information" (`tests/test_ios_age_range_private.py`).
public struct UnderageView: View {
    let isChecking: Bool
    /// Check Again ran and the answer still closes the app.
    let stillBlocked: Bool
    let checkAgain: () -> Void

    public init(isChecking: Bool, stillBlocked: Bool, checkAgain: @escaping () -> Void) {
        self.isChecking = isChecking
        self.stillBlocked = stillBlocked
        self.checkAgain = checkAgain
    }

    public var body: some View {
        SetupPage(titleText: Text(String(localized: "onboarding.age.title", defaultValue: "You need to be 18 to use cmux", bundle: .module)),
                  header: { SetupSymbol(name: "18.circle") }) {
            VStack(spacing: 14) {
                Text(message)
                    .foregroundStyle(theme.colors.label2)
                    .tint(theme.colors.label.color)
                    .accessibilityIdentifier("age.message")
                if stillBlocked {
                    Text(String(localized: "onboarding.age.still", defaultValue: "cmux still can’t confirm that you’re 18 or older.", bundle: .module))
                        .foregroundStyle(theme.colors.label)
                        .accessibilityIdentifier("age.still")
                }
            }
            .font(theme.type.body)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
        } actions: {
            PrimaryCapsule(LocalizedStringKey(String(localized: "onboarding.age.check", defaultValue: "Check Again", bundle: .module)),
                           isLoading: isChecking, action: checkAgain)
                .accessibilityIdentifier("age.check-again")
        }
    }

    private var message: AttributedString {
        let markdown = String(localized: "onboarding.age.message",
                              defaultValue: "The age range shared with cmux is under 18, the minimum age in our [Terms of Service](https://cmux.com/terms-of-service).",
                              bundle: .module)
        return (try? AttributedString(markdown: markdown)) ?? AttributedString(markdown)
    }
}
#endif
