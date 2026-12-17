#if os(iOS)
import CmuxConnectivityTelemetry
import CmuxMobileDesign
import CmuxSpinner
import OSLog
import SwiftUI
import UIKit

private let theme = CmuxMobileTheme.standard

/// The account's Cloud pages Settings lists (Cloud Machines, Automations) and its Connect GitHub
/// row. They come from the Chief module, which holds the account's Cloud calls; Settings only places them.
public struct SettingsCloudPages {
    public var machines: () -> AnyView
    public var automations: () -> AnyView
    public var connectGitHub: () -> AnyView

    public init(machines: @escaping () -> AnyView, automations: @escaping () -> AnyView, connectGitHub: @escaping () -> AnyView) {
        self.machines = machines
        self.automations = automations
        self.connectGitHub = connectGitHub
    }
}

/// Settings → Long-Press Menus (the Mac's Customize Right-Click Menus…): each menu's items,
/// on or off. Close Workspace and the Chief's own rows always stay.
struct LongPressMenusPage: View {
    @State private var hidden = CmuxMobileMenuCustomization.hidden()

    var body: some View {
        List {
            ForEach(CmuxMobileMenuCustomization.menus) { menu in
                Section(menu.title) {
                    ForEach(menu.items) { item in
                        Toggle(isOn: Binding(get: { !hidden.contains(item.id) }, set: { shown in
                            CmuxMobileMenuCustomization.setShown(shown, item.id)
                            hidden = CmuxMobileMenuCustomization.hidden()
                        })) {
                            SettingsLabel(verbatim: item.title, action: item.systemImage)
                        }
                        .accessibilityIdentifier("settings.menus.\(item.id)")
                    }
                }
            }
            Section {
                Button {
                    CmuxMobileMenuCustomization.reset()
                    hidden = []
                } label: {
                    SettingsLabel("Show All Items", action: "arrow.counterclockwise")
                }
                .disabled(hidden.isEmpty)
                .accessibilityIdentifier("settings.menus.reset")
            } footer: {
                Text("Items you turn off leave the long-press menu on this \(CmuxMobileDevice.name). The Mac's menus stay as they are.", bundle: .module)
            }
        }
        .settingsPage("Long-Press Menus")
    }
}

/// Help → Copy Logs (the Mac's Copy Logs): this app's own log from this launch, with its version,
/// on the clipboard for a bug report. Read off the main thread; private values stay redacted.
enum PhoneLogs {
    /// The most one line may take: a long message is cut here, with an ellipsis.
    nonisolated static let maxLineCharacters = 1_000
    /// The most the whole report may take on the clipboard (UTF-8 bytes), header included. The oldest lines go first.
    nonisolated static let maxReportBytes = 256 * 1024

    nonisolated static func clip(_ line: String) -> String {
        line.count > maxLineCharacters ? String(line.prefix(maxLineCharacters)) + "…" : line
    }

    /// `lines` joined, at most `maxBytes` long: the first `keeping` lines stay (the version header), then the newest of the rest.
    nonisolated static func capped(_ lines: [String], keeping header: Int = 3, maxBytes: Int = maxReportBytes) -> String {
        let text = lines.joined(separator: "\n")
        guard text.utf8.count > maxBytes else { return text }
        let head = lines.prefix(header).joined(separator: "\n")
        let note = "\n[older lines left out to keep this report small]\n"
        let budget = max(0, maxBytes - head.utf8.count - note.utf8.count)
        var tail = String(decoding: lines.dropFirst(header).joined(separator: "\n").utf8.suffix(budget), as: UTF8.self)
        // The cut may land mid-line (or mid-character): start at the next whole line.
        if let nl = tail.firstIndex(of: "\n") { tail = String(tail[tail.index(after: nl)...]) }
        return head + note + tail
    }

    /// The last hour of `dev.cmux.mobile` entries of this process, newest last, at most `limit`.
    nonisolated static func report(limit: Int = 800) -> String {
        let info = Bundle.main.infoDictionary ?? [:]
        var lines = [
            "cmux \(info["CFBundleShortVersionString"] as? String ?? "?") (\(info["CFBundleVersion"] as? String ?? "?")) \(Bundle.main.bundleIdentifier ?? "?")",
            "iOS \(ProcessInfo.processInfo.operatingSystemVersionString)",
            "",
        ]
        do {
            let store = try OSLogStore(scope: .currentProcessIdentifier)
            // Every entry of this process, filtered here: a store predicate dropped every entry on
            // the iOS 26.5 simulator (live run of this batch).
            let since = Date().addingTimeInterval(-3600)
            var kept: [String] = []
            let stamp = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
            for case let entry as OSLogEntryLog in try store.getEntries(at: store.position(date: since))
            where entry.subsystem == "dev.cmux.mobile" && entry.date >= since {
                kept.append(clip("\(entry.date.formatted(stamp)) [\(entry.category)] \(entry.composedMessage)"))
            }
            kept = Array(kept.suffix(limit))
            lines += kept.isEmpty ? [String(localized: "No log entries in the last hour.", bundle: .module)] : kept
        } catch {
            lines.append(String(localized: "The log could not be read: \(error.localizedDescription)", bundle: .module))
        }
        lines += ["", "Connectivity journal (\(ConnectivityTelemetry.shared.audience.rawValue)):"]
        let journal = ConnectivityJournal.applicationSupport().contents().split(separator: "\n").suffix(limit)
        lines += journal.isEmpty ? ["(empty)"] : journal.map { clip(String($0)) }
        return capped(lines)
    }
}

/// Help → Copy Logs, as a Settings row: copies, then says so.
struct CopyLogsRow: View {
    @State private var copying = false
    @State private var copied = false

    var body: some View {
        Button {
            copying = true
            Task {
                let text = await Task.detached(priority: .userInitiated) { PhoneLogs.report() }.value
                UIPasteboard.general.string = text
                copying = false
                copied = true
                theme.haptics.copy()
            }
        } label: {
            HStack {
                SettingsLabel("Copy Logs", action: "doc.on.clipboard", value: copied ? String(localized: "Copied", bundle: .module) : nil)
                if copying { Spacer(); CmuxSpinner() }
            }
        }
        .disabled(copying)
        .accessibilityIdentifier("settings.copyLogs")
    }
}
#endif
