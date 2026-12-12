#if os(iOS)
import CmuxMobileDesign
import CmuxTelemetryUplink
import SwiftUI
import UIKit

private let theme = CmuxMobileTheme.standard

/// What Settings shows of the verbose session timeline (``SessionTimeline``), read again when its grant or
/// switch changes and once a second while its page is open.
@MainActor
@Observable
final class SessionTimelineSettings {
    static let shared = SessionTimelineSettings()

    private(set) var status = SessionTimeline.shared.status()
    @ObservationIgnored private var observer: (any NSObjectProtocol)?

    private init() {
        observer = NotificationCenter.default.addObserver(forName: SessionTimeline.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    func refresh() {
        let next = SessionTimeline.shared.status()
        if next != status { status = next }
    }

    /// The person's switch: stored, and off deletes what the iPhone kept.
    func setSwitch(on: Bool) {
        UserDefaults.standard.set(on, forKey: SessionTimeline.switchKey)
        SessionTimeline.shared.setSwitch(on: on)
        refresh()
    }

    /// The row's value: "On", "Off", or that the account has none.
    var value: String {
        switch status.grant {
        case .granted: status.switchOn ? "On" : "Off"
        case .denied: "Not available"
        case .unknown: "Checking…"
        }
    }
}

/// Settings → Developer → Session Timeline: the switch of the verbose session timeline, what the iPhone
/// holds of it, and a copy of it. Team-only, so its text is not translated (as Settings → Internal).
struct SessionTimelinePage: View {
    @State private var model = SessionTimelineSettings.shared
    @State private var copied = false

    var body: some View {
        let status = model.status
        List {
            Section {
                Toggle(isOn: Binding(get: { status.grant == .granted && status.switchOn }, set: { model.setSwitch(on: $0) })) {
                    SettingsLabel(verbatim: "Record Session Timeline", symbol: "waveform.path.ecg")
                }
                .disabled(status.grant != .granted)
                .accessibilityIdentifier("settings.timeline.switch")
            } footer: {
                Text(verbatim: Self.explanation(status.grant))
                    .accessibilityIdentifier("settings.timeline.footer")
            }
            if status.isOn {
                Section {
                    row("Events on this \(CmuxMobileDevice.name)", "\(status.ringEvents)", id: "settings.timeline.events")
                    row("Sent today", "\(Self.kilobytes(status.uploadedBytesToday)) of \(Self.kilobytes(status.dailyUploadBytes))", id: "settings.timeline.sent")
                    if status.withheldToday > 0 {
                        row("Kept but not sent today", "\(status.withheldToday)", id: "settings.timeline.withheld")
                    }
                    if status.dropped > 0 {
                        row("Dropped in bursts", "\(status.dropped)", id: "settings.timeline.dropped")
                    }
                    Button {
                        UIPasteboard.general.string = String(decoding: SessionTimeline.shared.exportJSONLines(), as: UTF8.self)
                        copied = true
                    } label: {
                        SettingsLabel(verbatim: copied ? "Copied" : "Copy Timeline", symbol: copied ? "checkmark" : "doc.on.doc")
                    }
                    .accessibilityIdentifier("settings.timeline.copy")
                } header: {
                    Text(verbatim: "On This \(CmuxMobileDevice.name)")
                } footer: {
                    Text(verbatim: "The newest events stay on this \(CmuxMobileDevice.name), sent or not. Copy Timeline puts them on the clipboard as JSON lines.")
                }
            }
        }
        .navigationTitle(Text(verbatim: "Session Timeline"))
        .navigationBarTitleDisplayMode(.inline)
        .task {
            // The counts move while the page is open.
            while !Task.isCancelled {
                model.refresh()
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }
    }

    private func row(_ title: String, _ value: String, id: String) -> some View {
        HStack {
            Text(verbatim: title).foregroundStyle(theme.colors.label)
            Spacer()
            Text(verbatim: value).foregroundStyle(theme.colors.label3).monospacedDigit()
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(id)
    }

    static func kilobytes(_ bytes: Int) -> String {
        bytes >= 1_048_576 ? String(format: "%.1f MB", Double(bytes) / 1_048_576) : "\(bytes / 1024) KB"
    }

    static func explanation(_ grant: SessionTimeline.Grant) -> String {
        switch grant {
        case .granted:
            "On for cmux team accounts with a verified manaflow.ai email. It records how this app's connections behave: timings, sizes, counts and states of the link to your Macs, each request, the Workspaces list and calls to the cmux service. It never records workspace names, paths, chat or terminal content, keys or tokens. Turning it off stops it and deletes what this \(CmuxMobileDevice.name) kept."
        case .denied:
            "Only for cmux team accounts with a verified manaflow.ai email. Nothing is recorded for this account."
        case .unknown:
            "Asking the cmux service whether this account has it. Nothing is recorded until it answers."
        }
    }
}

/// The Session Timeline row, wherever a Developer section draws it.
struct SessionTimelineRow: View {
    @State private var model = SessionTimelineSettings.shared

    var body: some View {
        NavigationLink(value: SettingsRoute.feature("sessionTimeline")) {
            SettingsLabel(verbatim: "Session Timeline", symbol: "waveform.path.ecg", value: model.value)
        }
        .accessibilityIdentifier("settings.developer.sessionTimeline")
    }
}

/// Settings → Developer in a build that has no Developer section of its own (TestFlight, App Store): drawn
/// only for an account the service granted the session timeline, with that one row, so whoever has it on can
/// turn it off. Everyone else sees no section at all.
struct SessionTimelineDeveloperSection: View {
    @State private var model = SessionTimelineSettings.shared

    var body: some View {
        if model.status.grant == .granted {
            Section {
                SessionTimelineRow()
            } header: {
                Text(verbatim: "Developer")
            }
        }
    }
}
#endif
