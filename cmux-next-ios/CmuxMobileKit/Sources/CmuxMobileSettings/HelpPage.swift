#if os(iOS)
import CmuxConnectivityTelemetry
import CmuxMobileDesign
import CmuxTelemetryUplink
import SwiftUI
import UIKit

private let theme = CmuxMobileTheme.standard

/// Settings → Help: where to get help, and the diagnostics a bug report needs. Copy Logs lives
/// here (it was a row of the main list), next to the diagnostic code and the Share diagnostics
/// switch (docs/OBSERVABILITY.md, "Who sends").
struct HelpPage: View {
    /// How diagnostics sharing is decided on this build, for the row and its footer.
    enum Sharing: Equatable {
        /// The person's own switch (an App Store build, and not a cmux team account).
        case choice
        /// Always on: the cmux team's accounts and cmux INTERNAL.
        case always
        /// This build sends nothing (Debug, Demo, simulator).
        case none
    }

    /// The build's rule. `bundleID` is the app's, `audience` the signed-in account's.
    nonisolated static func sharing(bundleID: String?, audience: ConnectivityAudience) -> Sharing {
        switch bundleID {
        case "com.cmux.app": audience == .team ? .always : .choice
        case "dev.cmux.app.internal": .always
        default: .none
        }
    }

    static var currentSharing: Sharing { currentSharing(audience: ConnectivityTelemetry.shared.audience) }

    /// The build's rule for an account of `audience` (setup asks before the shared recorder may know the account).
    nonisolated static func currentSharing(audience: ConnectivityAudience) -> Sharing {
        #if DEBUG && targetEnvironment(simulator)
        // UI tests exercise the release switch without enabling uploads on a developer build.
        if ProcessInfo.processInfo.environment["CMUX_MOBILE_TEST_DIAGNOSTICS_CHOICE"] == "1" { return .choice }
        #endif
        return sharing(bundleID: Bundle.main.bundleIdentifier, audience: audience)
    }

    @State private var codeCopied = false

    private var code: String { TelemetryUplink.shared.diagnosticCode }

    var body: some View {
        List {
            Section {
                LinkRow("Help center", symbol: "questionmark.circle", url: "https://cmux.com/next/docs")
                // The Mac's Help links (menu bar and Help menu).
                LinkRow("Troubleshooting and Support", symbol: "lifepreserver", url: "https://cmux.com/support")
                // The new-issue page, not the Mac's prefilled bug report form: that form requires a macOS
                // version, a Mac chip and an install method, none of which an iPhone report has.
                LinkRow("Send feedback", symbol: "envelope", url: "https://github.com/manaflow-ai/cmux/issues/new")
                    .accessibilityIdentifier("settings.sendFeedback")
            }
            Section {
                DiagnosticsSharingRow()
                if !code.isEmpty {
                    Button {
                        UIPasteboard.general.string = code
                        codeCopied = true
                        theme.haptics.copy()
                    } label: {
                        SettingsLabel("Diagnostic code", symbol: "number", value: codeCopied ? String(localized: "Copied") : code)
                    }
                    .accessibilityIdentifier("settings.diagnostics.code")
                }
                CopyLogsRow()
            } header: {
                Text("Diagnostics")
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    DiagnosticsSharingNotice()
                    if !code.isEmpty {
                        Text("Give the diagnostic code to cmux support so they can find this iPhone's connection report.")
                    }
                    Text("Copy Logs puts this app's recent log on the clipboard for a bug report.")
                }
            }
        }
        .settingsPage("Help")
    }
}

/// Settings and Help both stay in sync through AppStorage. Use the preference writer for immediate
/// changes to telemetry collection as well as the UserDefaults notification observed by crash reporting.
struct DiagnosticsSharingRow: View {
    @AppStorage(TelemetryPreference.key) private var shares = TelemetryPreference.appStoreDefaultOn

    var body: some View {
        let title = String(localized: "mobile.diagnostics.share", defaultValue: "Share diagnostics", bundle: .module)
        switch HelpPage.currentSharing {
        case .choice:
            Toggle(isOn: Binding(get: { shares }, set: { TelemetryPreference.setUserChoice($0) })) {
                SettingsLabel(verbatim: title, symbol: "waveform.path.ecg")
            }
            .accessibilityIdentifier("settings.diagnostics.share")
        case .always:
            SettingsLabel(verbatim: title, symbol: "waveform.path.ecg", value: String(localized: "On"))
                .accessibilityIdentifier("settings.diagnostics.share")
        case .none:
            EmptyView()
        }
    }
}

struct DiagnosticsSharingNotice: View {
    var body: some View {
        let sharing = HelpPage.currentSharing
        if sharing != .none {
            VStack(alignment: .leading, spacing: 6) {
                if sharing == .always {
                    Text("Always on for cmux team accounts and cmux INTERNAL. Reports from cmux team accounts include the account ID.")
                }
                Text(String(localized: "mobile.diagnostics.notice", defaultValue: "cmux keeps connection, performance and feature usage reports for 30 days under a random installation ID. Our crash reporting provider may retain your IP address and use it to estimate your location. Reports exclude terminal content, messages and files.", bundle: .module))
                DiagnosticsSharingPolicyLink()
            }
            .accessibilityIdentifier("settings.diagnostics.notice")
        }
    }
}

/// The compact disclosure shown under the top-level Settings toggle.
/// The Help page keeps the fuller collection description below its Diagnostics section.
struct DiagnosticsSharingPolicyLink: View {
    var body: some View {
        if let url = URL(string: "https://cmux.com/privacy-policy") {
            Link(String(localized: "mobile.diagnostics.policy", defaultValue: "Privacy Policy", bundle: .module), destination: url)
                .tint(.blue)
                .accessibilityIdentifier("settings.diagnostics.policy")
        }
    }
}
#endif
