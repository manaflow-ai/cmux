#if os(iOS)
import CmuxMobileDesign
import CmuxTelemetryUplink
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// Setup's optional Share diagnostics page: only for an App Store account that is not the cmux team's and has no
/// stored choice (``DiagnosticsSharingMode/offersOnboardingChoice(isTeam:defaults:)``).
///
/// Shaped like the analytics page popular apps put in onboarding (Brave's "Make Brave Better") and like the
/// permissions page before it: one switch in a grouped row, off, what it sends under it, then the page's usual
/// Continue. Declining is doing nothing: Continue with the switch off. Nothing is sent before the person turns the
/// switch on and taps Continue: the build's default is off (``TelemetryPreference/appStoreDefaultOn``), and Continue
/// stores the switch through ``TelemetryPreference/setUserChoice(_:defaults:)``, the writer Settings' switch uses, so
/// the uplink and Sentry follow it at once and setup never asks again. Leaving another way (Back) stores nothing.
struct DiagnosticsStep: View {
    let next: () -> Void
    @State private var shares = false
    /// Set by the first Continue, so a second tap mid-push stores nothing else.
    @State private var answered = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        SetupPage(titleText: Text(String(localized: "onboarding.diagnostics.page.title", defaultValue: "Help improve cmux", bundle: .module)),
                  header: { SetupSymbol(name: "stethoscope") }) {
            VStack(spacing: 14) {
                Text(String(localized: "onboarding.diagnostics.page.intro", defaultValue: "Diagnostics help us find crashes and fix connection problems. Sharing stays off unless you turn it on.", bundle: .module))
                    .font(theme.type.rowSubtitle)
                    .foregroundStyle(theme.colors.label2)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 360)
                switchRow
                VStack(alignment: .leading, spacing: 8) {
                    Text(String(localized: "onboarding.diagnostics.ip", defaultValue: "When you share, our crash reporting provider may use your IP address to estimate your approximate location.", bundle: .module))
                    Text(String(localized: "onboarding.diagnostics.retention", defaultValue: "Usage, performance and connection reports are kept for 30 days under a random installation ID. Reports never include terminal content, messages or files.", bundle: .module))
                    Text(String(localized: "onboarding.diagnostics.settings", defaultValue: "You can change this anytime in Settings.", bundle: .module))
                        .accessibilityIdentifier("setup.diagnostics.settings")
                    if let url = URL(string: "https://cmux.com/privacy-policy") {
                        Link(String(localized: "onboarding.diagnostics.policy", defaultValue: "Privacy Policy", bundle: .module), destination: url)
                            .fontWeight(.semibold)
                            .accessibilityIdentifier("setup.diagnostics.policy")
                    }
                }
                .font(theme.type.meta)
                .foregroundStyle(theme.colors.label2)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 16)
                .frame(maxWidth: 520, alignment: .leading)
            }
        } actions: {
            PrimaryCapsule("Continue") {
                guard !answered else { return }
                answered = true
                TelemetryPreference.setUserChoice(shares)
                next()
            }
            .allowsHitTesting(!answered)
            .accessibilityIdentifier("setup.diagnostics.continue")
        }
    }

    /// The switch, as iOS Settings draws one (HIG Toggles: a switch in a list row that says what it controls).
    private var switchRow: some View {
        Toggle(isOn: Binding(get: { shares }, set: { on in
            theme.haptics.selection()
            shares = on
        })) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                if !typeSize.isAccessibilitySize {
                    Image(systemName: "chart.bar")
                        .font(theme.type.rowTitle)
                        .foregroundStyle(theme.colors.label)
                        .frame(width: 26)
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 3) {
                    UnbrokenText(String(localized: "onboarding.diagnostics.switch", defaultValue: "Share diagnostics", bundle: .module))
                        .foregroundStyle(theme.colors.label)
                    Text(String(localized: "onboarding.diagnostics.switch.detail", defaultValue: "Usage, performance, crash and connection reports", bundle: .module))
                        .font(theme.type.rowSubtitle)
                        .foregroundStyle(theme.colors.label2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .toggleStyle(.cmuxMobileSwitch)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: 520)
        .background((colorScheme == .dark ? theme.colors.surface : theme.colors.bgGrouped).color,
                    in: .rect(cornerRadius: theme.metrics.groupRadius, style: .continuous))
        .accessibilityIdentifier("setup.diagnostics.toggle")
    }
}
#endif
