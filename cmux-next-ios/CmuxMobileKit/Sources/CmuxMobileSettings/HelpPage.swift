#if os(iOS)
import CmuxConnectivityTelemetry
import CmuxMobileDesign
import CmuxTelemetryUplink
import SwiftUI
import UIKit

private let theme = CmuxMobileTheme.standard

/// Settings → Help: where to get help, and the diagnostics a bug report needs. Copy Logs lives
/// here (it was a row of the main list), next to the diagnostic code. The Share diagnostics switch is
/// on the Settings root itself (``DiagnosticsSharingRow``; docs/OBSERVABILITY.md, "Who sends").
struct HelpPage: View {
    /// How diagnostics sharing is decided on this build, for the row and its footer.
    enum Sharing: Equatable {
        /// The person's own switch (an App Store or cmux β build, and not a cmux team account).
        case choice
        /// Always on: the cmux team's accounts and cmux INTERNAL.
        case always
        /// This build sends nothing (Debug, Demo, simulator).
        case none
    }

    /// The build's rule. `bundleID` is the app's, `audience` the signed-in account's.
    static func sharing(bundleID: String?, audience: ConnectivityAudience) -> Sharing {
        switch bundleID {
        // cmux β (the public TestFlight beta) is the AppStore configuration under its own bundle id.
        case "com.cmux.app", "com.cmux.app.beta": audience == .team ? .always : .choice
        case "dev.cmux.app.internal": .always
        default: .none
        }
    }

    static var currentSharing: Sharing {
        #if DEBUG && targetEnvironment(simulator)
        // UI tests exercise the release switch without enabling uploads on a developer build.
        if ProcessInfo.processInfo.environment["CMUX_MOBILE_TEST_DIAGNOSTICS_CHOICE"] == "1" { return .choice }
        #endif
        return sharing(bundleID: Bundle.main.bundleIdentifier, audience: ConnectivityTelemetry.shared.audience)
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
                if !code.isEmpty {
                    Button {
                        UIPasteboard.general.string = code
                        codeCopied = true
                        theme.haptics.copy()
                    } label: {
                        SettingsLabel("Diagnostic code", action: "number", value: codeCopied ? String(localized: "Copied") : code)
                    }
                    .accessibilityIdentifier("settings.diagnostics.code")
                }
                CopyLogsRow()
            } header: {
                Text("Diagnostics")
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    if !code.isEmpty {
                        Text("Give the diagnostic code to cmux support so they can find this \(CmuxMobileDevice.name)'s connection report.")
                    }
                    Text("Copy Logs puts this app's recent log on the clipboard for a bug report.")
                }
            }
        }
        .settingsPage("Help")
    }
}

/// Settings → Send crash reports, beside Share diagnostics on the root: Sentry only, on until the person
/// turns it off (``TelemetryPreference/appStoreSendsCrashReports(_:)``; someone who turned Share diagnostics
/// off before the split starts off). Same shapes as ``DiagnosticsSharingRow``.
struct DiagnosticsCrashReportsRow: View {
    let sharing: HelpPage.Sharing
    @AppStorage(TelemetryPreference.crashReportsKey) private var choice: Bool?
    @AppStorage(TelemetryPreference.key) private var legacyChoice: Bool?

    var body: some View {
        switch sharing {
        case .choice:
            Toggle(isOn: Binding(get: { choice ?? legacyChoice ?? TelemetryPreference.crashReportsDefaultOn },
                                 set: { TelemetryPreference.setCrashReportsChoice($0) })) { label }
                .accessibilityIdentifier("settings.diagnostics.crashReports")
        case .always:
            Toggle(isOn: .constant(true)) { label }
                .disabled(true)
                .accessibilityIdentifier("settings.diagnostics.crashReports")
        case .none:
            EmptyView()
        }
    }

    private var label: SettingsTileLabel {
        SettingsTileLabel(verbatim: String(localized: "mobile.diagnostics.crashReports", defaultValue: "Send crash reports", bundle: .module),
                          symbol: SettingsSearchIndex.crashReports.symbol, tint: SettingsSearchIndex.crashReports.tint)
    }
}

/// Settings → Share diagnostics, on the root itself: the one switch there, every other root row opens a
/// page, so the person sees the choice without looking for it. A native switch where the person chooses
/// (``HelpPage/Sharing/choice``), on and dimmed where the build always sends (``HelpPage/Sharing/always``),
/// nothing where it sends nothing. Usage and performance reports only; crash reports have their own switch
/// (``DiagnosticsCrashReportsRow``). The setter posts ``TelemetryPreference/didChange``, so collection
/// follows at once.
struct DiagnosticsSharingRow: View {
    let sharing: HelpPage.Sharing
    @AppStorage(TelemetryPreference.key) private var shares = TelemetryPreference.appStoreDefaultOn

    var body: some View {
        switch sharing {
        case .choice:
            Toggle(isOn: Binding(get: { shares }, set: { TelemetryPreference.setUserChoice($0) })) { label }
                .accessibilityIdentifier("settings.diagnostics.share")
        case .always:
            Toggle(isOn: .constant(true)) { label }
                .disabled(true)
                .accessibilityIdentifier("settings.diagnostics.share")
        case .none:
            EmptyView()
        }
    }

    private var label: SettingsTileLabel {
        SettingsTileLabel(verbatim: String(localized: "mobile.diagnostics.share", defaultValue: "Share diagnostics", bundle: .module),
                          symbol: SettingsSearchIndex.diagnostics.symbol, tint: SettingsSearchIndex.diagnostics.tint)
    }
}

/// The Share diagnostics row's footer: why it helps, what is kept and for how long, and the policy.
struct DiagnosticsSharingNotice: View {
    let sharing: HelpPage.Sharing

    var body: some View {
        if sharing != .none {
            VStack(alignment: .leading, spacing: 6) {
                if sharing == .choice {
                    Text(String(localized: "mobile.diagnostics.why", defaultValue: "Crash and connection reports help us find and fix problems in cmux.", bundle: .module))
                }
                if sharing == .always {
                    Text("Always on for cmux team accounts and cmux INTERNAL. Reports from cmux team accounts include the account ID.")
                }
                Text(String(localized: "mobile.diagnostics.notice", defaultValue: "cmux keeps connection, performance and feature usage reports for 30 days under a random installation ID. Our crash reporting provider may retain your IP address and use it to estimate your location. Reports exclude terminal content, messages and files.", bundle: .module))
                    // On the disclosure, not the stack: a stack's identifier replaces its children's, and the
                    // policy link lost `settings.diagnostics.policy` (DiagnosticsSharingUITests).
                    .accessibilityIdentifier("settings.diagnostics.notice")
                DiagnosticsSharingPolicyLink()
            }
        }
    }
}

/// The Privacy Policy link at the end of ``DiagnosticsSharingNotice``.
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
