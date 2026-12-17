#if os(iOS)
import CmuxMobileDesign
import CmuxTelemetryUplink
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// Setup's optional Share diagnostics page: only for an App Store account that is not the cmux team's and has no
/// stored choice (``DiagnosticsSharingMode/offersOnboardingChoice(isTeam:defaults:)``). Nothing is sent before the
/// person taps Share Diagnostics: the build's default is off (``TelemetryPreference/appStoreDefaultOn``), and either
/// answer is stored through ``TelemetryPreference/setUserChoice(_:defaults:)``, the writer Settings' switch uses, so
/// the uplink and Sentry follow it at once and setup never asks again. The two answers are the same size, style and
/// place: declining takes exactly what sharing takes.
struct DiagnosticsStep: View {
    let next: () -> Void
    /// Set by the first tap, so a second tap mid-push stores nothing else.
    @State private var answered = false

    var body: some View {
        SetupPage(titleText: Text(String(localized: "onboarding.diagnostics.title", defaultValue: "Share diagnostics with cmux?", bundle: .module)),
                  header: { SetupSymbol(name: "stethoscope") }) {
            VStack(alignment: .leading, spacing: 16) {
                Text(String(localized: "onboarding.diagnostics.intro", defaultValue: "Diagnostics help us find crashes and fix connection problems. Sharing is optional and stays off unless you turn it on.", bundle: .module))
                    .font(theme.type.rowSubtitle)
                    .foregroundStyle(theme.colors.label2)
                    .fixedSize(horizontal: false, vertical: true)
                VStack(alignment: .leading, spacing: 10) {
                    Text(String(localized: "onboarding.diagnostics.sends", defaultValue: "If you share, cmux sends:", bundle: .module))
                        .font(theme.type.rowSubtitle.weight(.semibold))
                        .foregroundStyle(theme.colors.label)
                    item("chart.bar", String(localized: "onboarding.diagnostics.usage", defaultValue: "Usage and performance reports", bundle: .module))
                    item("exclamationmark.triangle", String(localized: "onboarding.diagnostics.crashes", defaultValue: "Crash reports", bundle: .module))
                    item("antenna.radiowaves.left.and.right", String(localized: "onboarding.diagnostics.connection", defaultValue: "Connection reports", bundle: .module))
                    item("location", String(localized: "onboarding.diagnostics.location", defaultValue: "Your IP address, which our crash reporting provider may use to estimate your approximate location", bundle: .module))
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("setup.diagnostics.sends")
                VStack(alignment: .leading, spacing: 6) {
                    Text(String(localized: "onboarding.diagnostics.retention", defaultValue: "Usage, performance and connection reports are kept for 30 days under a random installation ID. Reports never include terminal content, messages or files.", bundle: .module))
                    Text(String(localized: "onboarding.diagnostics.settings", defaultValue: "You can change this anytime in Settings.", bundle: .module))
                        .accessibilityIdentifier("setup.diagnostics.settings")
                    if let url = URL(string: "https://cmux.com/privacy-policy") {
                        Link(String(localized: "onboarding.diagnostics.policy", defaultValue: "Privacy Policy", bundle: .module), destination: url)
                            .fontWeight(.semibold)
                            .foregroundStyle(theme.colors.label)
                            .underline()
                            .accessibilityIdentifier("setup.diagnostics.policy")
                    }
                }
                .font(theme.type.meta)
                .foregroundStyle(theme.colors.label2)
                .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: 360, alignment: .leading)
        } actions: {
            answer(String(localized: "onboarding.diagnostics.share", defaultValue: "Share Diagnostics", bundle: .module), shares: true)
                .accessibilityIdentifier("setup.diagnostics.share")
            answer(String(localized: "onboarding.diagnostics.decline", defaultValue: "Don’t Share", bundle: .module), shares: false)
                .accessibilityIdentifier("setup.diagnostics.decline")
        }
    }

    private func item(_ symbol: String, _ title: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: symbol)
                .frame(width: 22)
                .foregroundStyle(theme.colors.label2)
                .accessibilityHidden(true)
            Text(title)
                .foregroundStyle(theme.colors.label)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(theme.type.rowSubtitle)
    }

    /// One answer. Both use the same capsule, so neither is the page's "default" look.
    private func answer(_ title: String, shares: Bool) -> some View {
        Button {
            guard !answered else { return }
            answered = true
            TelemetryPreference.setUserChoice(shares)
            theme.haptics.selection()
            next()
        } label: {
            Text(verbatim: title)
        }
        .buttonStyle(CmuxMobileCapsuleStyle(size: .large, kind: .provider))
        .allowsHitTesting(!answered)
    }
}
#endif
