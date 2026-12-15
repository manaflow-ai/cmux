#if os(iOS)
import CmuxMobileDesign
import CmuxTelemetryUplink
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// Setup's Share diagnostics question: asked once, in onboarding only, of a person who can choose and has
/// stored no choice (an App Store build and not a cmux team account; `SetupFlow.plan`'s `asksDiagnostics`).
///
/// It says what sharing sends (usage, performance, crash and connection reports, and that the crash
/// reporting provider may keep the IP address and estimate an approximate location from it), what it never
/// sends, that Settings changes the choice later, and links the privacy policy. The two answers are the same
/// button, side by side in weight and one tap each: declining is as easy as accepting, and neither is
/// preselected. Either answer is stored with `TelemetryPreference.setUserChoice`, the writer Settings' switch
/// uses, so the uplink and crash reporting follow it at once and the question is not asked again. Leaving
/// the page without answering (Sign out, quitting the app) stores nothing.
struct DiagnosticsStep: View {
    let next: () -> Void

    /// Where the choice is stored; a test passes its own suite.
    var defaults: UserDefaults = .standard
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        SetupPage(text: Text(DiagnosticsOptInCopy.title), header: { SetupSymbol(name: "waveform.path.ecg") }) {
            VStack(spacing: 20) {
                Text(DiagnosticsOptInCopy.detail)
                    .font(theme.type.rowSubtitle)
                    .foregroundStyle(theme.colors.label2)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("setup.diagnostics.detail")
                VStack(alignment: .leading, spacing: 16) {
                    // visible-only: three fixed rows (DiagnosticsOptInCopy.facts), never a growing list.
                    ForEach(DiagnosticsOptInCopy.facts) { fact in
                        DiagnosticsFactRow(fact: fact)
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                // The sign-in capsules' fill: raised in dark, a light gray in light.
                .background(colorScheme == .dark ? theme.colors.surface.color : theme.colors.fill.color,
                            in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                VStack(spacing: 4) {
                    Text(DiagnosticsOptInCopy.settings)
                        .font(theme.type.meta)
                        .foregroundStyle(theme.colors.label2)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("setup.diagnostics.settings")
                    if let url = DiagnosticsOptInCopy.policyURL {
                        Link(DiagnosticsOptInCopy.policy, destination: url)
                            .font(theme.type.meta.weight(.semibold))
                            .tint(.blue)
                            .frame(minHeight: 44)
                            .contentShape(.rect)
                            .accessibilityIdentifier("setup.diagnostics.policy")
                    }
                }
            }
            .frame(maxWidth: 440)
        } actions: {
            answer(DiagnosticsOptInCopy.accept, shares: true)
                .accessibilityIdentifier("setup.diagnostics.share")
            answer(DiagnosticsOptInCopy.decline, shares: false)
                .accessibilityIdentifier("setup.diagnostics.decline")
        }
    }

    /// One answer. Both take the same capsule (size, fill and type), so neither reads as the expected one.
    private func answer(_ title: String, shares: Bool) -> some View {
        Button {
            Self.store(shares: shares, defaults: defaults)
            next()
        } label: {
            Text(title)
        }
        .buttonStyle(CmuxMobileCapsuleStyle(size: .large, kind: .provider))
        .frame(maxWidth: 440)
    }
}

extension DiagnosticsStep {
    /// Stores an answer with the preference's own writer, which tells the uplink at once (crash reporting
    /// hears the `UserDefaults` change). Only a tap on one of the two answers calls it.
    nonisolated static func store(shares: Bool, defaults: UserDefaults = .standard) {
        TelemetryPreference.setUserChoice(shares, defaults: defaults)
    }
}

/// One line of what sharing diagnostics does: a symbol, what it is about and the sentence.
struct DiagnosticsFact: Identifiable, Sendable {
    let id: String
    let symbol: String
    let title: String
    let detail: String
}

private struct DiagnosticsFactRow: View {
    let fact: DiagnosticsFact

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: fact.symbol)
                .font(theme.type.rowTitle)
                .foregroundStyle(theme.colors.label2)
                .frame(width: 24)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(fact.title)
                    .font(theme.type.rowTitle)
                    .foregroundStyle(theme.colors.label)
                Text(fact.detail)
                    .font(theme.type.rowSubtitle)
                    .foregroundStyle(theme.colors.label2)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("setup.diagnostics.fact.\(fact.id)")
    }
}

/// The question's words, from this module's catalog (nine languages).
enum DiagnosticsOptInCopy {
    /// The catalog's bundle.
    static var bundle: Bundle { .module }

    static var title: String {
        String(localized: "onboarding.diagnostics.title", defaultValue: "Help improve cmux?", bundle: .module)
    }

    static var detail: String {
        String(localized: "onboarding.diagnostics.detail",
               defaultValue: "Share diagnostics so we can fix crashes and connection problems sooner. This is optional, and cmux works the same either way.",
               bundle: .module)
    }

    static var settings: String {
        String(localized: "onboarding.diagnostics.settings", defaultValue: "You can change this at any time in Settings.", bundle: .module)
    }

    static var policy: String {
        String(localized: "onboarding.diagnostics.policy", defaultValue: "Privacy Policy", bundle: .module)
    }

    static var accept: String {
        String(localized: "onboarding.diagnostics.accept", defaultValue: "Share diagnostics", bundle: .module)
    }

    static var decline: String {
        String(localized: "onboarding.diagnostics.decline", defaultValue: "Don’t share", bundle: .module)
    }

    /// The policy Settings' Share diagnostics row links.
    static let policyURL = URL(string: "https://cmux.com/privacy-policy")

    /// What is sent, what the IP address is used for, and what is never sent.
    static var facts: [DiagnosticsFact] {
        [
            DiagnosticsFact(
                id: "sent", symbol: "chart.bar",
                title: String(localized: "onboarding.diagnostics.sent.title", defaultValue: "What is sent", bundle: .module),
                detail: String(localized: "onboarding.diagnostics.sent.detail",
                               defaultValue: "Usage, performance, crash and connection reports.", bundle: .module)),
            DiagnosticsFact(
                id: "location", symbol: "location",
                title: String(localized: "onboarding.diagnostics.location.title", defaultValue: "IP address and location", bundle: .module),
                detail: String(localized: "onboarding.diagnostics.location.detail",
                               defaultValue: "Our crash reporting provider may keep your IP address and use it to estimate your approximate location.",
                               bundle: .module)),
            DiagnosticsFact(
                id: "excluded", symbol: "lock",
                title: String(localized: "onboarding.diagnostics.excluded.title", defaultValue: "What is never sent", bundle: .module),
                detail: String(localized: "onboarding.diagnostics.excluded.detail",
                               defaultValue: "Terminal content, messages and files.", bundle: .module)),
        ]
    }
}
#endif
