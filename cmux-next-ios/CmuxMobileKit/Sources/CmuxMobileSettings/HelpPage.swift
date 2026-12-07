#if os(iOS)
import CmuxConnectivityTelemetry
import CmuxMobileDesign
import CmuxMobileModel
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
        /// Always on: the cmux team's accounts and TestFlight builds.
        case always
        /// This build sends nothing (Debug, Demo, simulator).
        case none
    }

    /// The build's rule. `bundleID` is the app's, `audience` the signed-in account's.
    static func sharing(bundleID: String?, audience: ConnectivityAudience) -> Sharing {
        switch bundleID {
        case "com.cmux.app": audience == .team ? .always : .choice
        case "dev.cmux.app.internal": .always
        default: .none
        }
    }

    @Environment(\.openURL) private var openURL
    @State private var shares = TelemetryPreference.appStoreShares()
    @State private var codeCopied = false

    private var sharing: Sharing { Self.sharing(bundleID: Bundle.main.bundleIdentifier, audience: ConnectivityTelemetry.shared.audience) }
    private var code: String { TelemetryUplink.shared.diagnosticCode }

    var body: some View {
        List {
            Section {
                LinkRow("Help center", symbol: "questionmark.circle", url: "https://cmux.com/docs")
                // The Mac's Help links (menu bar and Help menu).
                LinkRow("Troubleshooting and Support", symbol: "lifepreserver", url: "https://cmux.com/support")
                // The new-issue page, not the Mac's prefilled bug report form: that form requires a macOS
                // version, a Mac chip and an install method, none of which an iPhone report has.
                LinkRow("Send feedback", symbol: "envelope", url: "https://github.com/manaflow-ai/cmux/issues/new")
                    .accessibilityIdentifier("settings.sendFeedback")
                Button {
                    AppRatingPromptStore.shared.markRatedFromSettings()
                    openURL(AppRatingPromptStore.writeReviewURL)
                } label: {
                    HStack {
                        SettingsLabel("Rate cmux on the App Store", symbol: "star")
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(theme.colors.label3)
                    }
                }
                .accessibilityIdentifier("settings.rateApp")
            }
            Section {
                switch sharing {
                case .choice:
                    Toggle(isOn: $shares) {
                        SettingsLabel("Share diagnostics", symbol: "waveform.path.ecg")
                    }
                    .onChange(of: shares) { _, value in TelemetryPreference.setUserChoice(value) }
                    .accessibilityIdentifier("settings.diagnostics.share")
                case .always:
                    SettingsLabel("Share diagnostics", symbol: "waveform.path.ecg", value: String(localized: "On"))
                        .accessibilityIdentifier("settings.diagnostics.share")
                case .none:
                    EmptyView()
                }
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
                    switch sharing {
                    case .choice:
                        Text("Sends connection, performance and crash information to cmux so problems can be found and fixed. It is tied to a random code for this installation, not your name or email. It never includes your terminal, messages or files.")
                    case .always:
                        Text("Always on for cmux team accounts and TestFlight builds. It never includes your terminal, messages or files.")
                    case .none:
                        EmptyView()
                    }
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
#endif
