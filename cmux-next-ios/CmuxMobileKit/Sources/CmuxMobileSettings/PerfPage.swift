#if os(iOS) && DEBUG
import CmuxMobileDesign
import CmuxMobileModel
import CoreTransferable
import SwiftUI
import UIKit
import UniformTypeIdentifiers

private let theme = CmuxMobileTheme.standard

/// The monitor's recording as a JSON file (`PerfTools.recording()`), read from the monitor when
/// it is shared: AirDrop, Files or Mail take it from the share sheet.
struct PerfRecordingFile: Transferable {
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .json) { _ in
            let data = await MainActor.run { PerfTools.shared.recording() } ?? Data("{}".utf8)
            let file = FileManager.default.temporaryDirectory.appending(path: PerfTools.recordingFileName(at: Date()))
            try data.write(to: file, options: .atomic)
            return SentTransferredFile(file)
        }
    }
}

/// Settings > Developer > Performance (DEBUG and Demo builds): the performance monitor and its
/// dashboard's address, and the Workspaces stress bench: a load started and stopped at any time,
/// with the last run's numbers. The work is CmuxMobileShell's (`PerfHub`); this page only asks.
struct PerfPage: View {
    @State private var tools = PerfTools.shared
    @State private var seconds: Double = 60
    /// "": the finger scrolls; `skim` or `hard`: the bench does (`PerfTools.Load.scrollStyle`).
    @State private var scroll = ""
    @State private var wholeList = false
    @AppStorage(DevSwitches.key(PerfTools.switchName)) private var monitor = "off"

    var body: some View {
        List {
            ListLoadSection()

            Section {
                Toggle(isOn: Binding(get: { monitor == "on" }, set: { tools.setMonitoring($0) })) {
                    SettingsLabel(verbatim: "Performance Monitor", symbol: "gauge.with.dots.needle.67percent")
                }
                .accessibilityIdentifier("settings.perf.monitor")
                ForEach(tools.addresses, id: \.self) { address in // visible-only: this iPhone's few addresses
                    Button {
                        UIPasteboard.general.string = address
                    } label: {
                        HStack {
                            Text(verbatim: address).font(theme.type.rowTitle.monospaced()).foregroundStyle(theme.colors.label)
                            Spacer()
                            Image(systemName: "doc.on.doc").foregroundStyle(theme.colors.label2)
                        }
                    }
                    .accessibilityIdentifier("settings.perf.address")
                }
                if tools.monitoring {
                    ShareLink(item: PerfRecordingFile(), preview: SharePreview(Text(verbatim: "cmux performance recording"))) {
                        SettingsLabel(verbatim: "Share Recording", symbol: "square.and.arrow.up")
                    }
                    .accessibilityIdentifier("settings.perf.share")
                }
                if !tools.latest.isEmpty {
                    Text(verbatim: tools.latest)
                        .font(theme.type.meta.monospacedDigit())
                        .foregroundStyle(theme.colors.label2)
                        .accessibilityIdentifier("settings.perf.latest")
                }
            } header: {
                Text(verbatim: "Monitor")
            } footer: {
                Text(verbatim: tools.monitoring
                     ? (tools.addresses.isEmpty
                        ? "Measuring. The dashboard has no address yet: join the Mac's Wi-Fi or tailnet."
                        : "Open an address in a browser on the Mac (same Wi-Fi or tailnet) while you use the app. Tap one to copy it. The dashboard answers only while cmux is in front. Share Recording sends the last ten minutes as a file: every hold of the main thread with its stack.")
                     : "Measures CPU, memory, frames, stalls and the Workspaces list's layout shifts once a second, and serves a live dashboard to the Mac.")
            }

            Section {
                if let running = tools.running {
                    Button(role: .destructive) {
                        tools.stop()
                    } label: {
                        SettingsLabel(verbatim: "Stop \(running.title)", symbol: "stop.circle")
                    }
                    .accessibilityIdentifier("settings.perf.stop")
                } else {
                    Picker(selection: $seconds) {
                        Text(verbatim: "Until stopped").tag(0.0)
                        Text(verbatim: "30 s").tag(30.0)
                        Text(verbatim: "60 s").tag(60.0)
                        Text(verbatim: "3 min").tag(180.0)
                        Text(verbatim: "10 min").tag(600.0)
                    } label: {
                        SettingsLabel(verbatim: "Run for", symbol: "timer")
                    }
                    .pickerStyle(.menu)
                    .accessibilityIdentifier("settings.perf.seconds")
                    Picker(selection: $scroll) {
                        Text(verbatim: "No").tag("")
                        Text(verbatim: "Skim").tag("skim")
                        Text(verbatim: "Hard: flings, turns, crawls").tag("hard")
                    } label: {
                        SettingsLabel(verbatim: "Scroll the list for me", symbol: "arrow.up.and.down")
                    }
                    .pickerStyle(.menu)
                    .accessibilityIdentifier("settings.perf.scroll")
                    Toggle(isOn: $wholeList) {
                        SettingsLabel(verbatim: "Every workspace at once (no pages)", symbol: "list.bullet")
                    }
                    .accessibilityIdentifier("settings.perf.whole")
                    ForEach(PerfTools.presets) { preset in
                        Button {
                            var load = preset
                            load.seconds = seconds
                            load.autoScroll = !scroll.isEmpty
                            load.scrollStyle = scroll.isEmpty ? "skim" : scroll
                            load.wholeList = wholeList
                            tools.start(load)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: preset.title).font(theme.type.rowTitle).foregroundStyle(theme.colors.label)
                                Text(verbatim: preset.summary).font(theme.type.meta).foregroundStyle(theme.colors.label2)
                            }
                        }
                        .accessibilityIdentifier("settings.perf.start.\(preset.id)")
                    }
                }
            } header: {
                Text(verbatim: "Workspaces stress bench")
            } footer: {
                Text(verbatim: tools.running.map { "Running: \($0.summary). The Workspaces tab shows the bench's Mac alone; Stop puts your own list back." }
                     ?? "Starts a fake busy Mac through the app's real live path and opens Workspaces. Scroll, fold, search and open rows as usual; nothing reaches a real Mac. Also: cmux-dev://stress?preset=aziz&seconds=60&scroll=1 and cmux-dev://stress?stop=1.")
            }

            if !tools.lastResult.isEmpty {
                Section {
                    ForEach(Array(tools.lastResult.enumerated()), id: \.offset) { _, line in // visible-only: a run's eight result lines
                        Text(verbatim: line)
                            .font(theme.type.meta)
                            .foregroundStyle(line.hasPrefix("FAIL") ? theme.colors.danger : theme.colors.label)
                    }
                } header: {
                    Text(verbatim: "Last run")
                }
                .accessibilityIdentifier("settings.perf.result")
            }
        }
        .settingsPage("Performance")
    }
}

/// The last cold Workspaces list load, read every 2 s: its total, the phase that took longest, the
/// bytes, and what the phone and the Mac agreed on (`WorkspaceListLoad`). The dashboard draws each
/// load's phases; this is the one line to read on the phone itself.
private struct ListLoadSection: View {
    @State private var load: WorkspaceListLoad?

    var body: some View {
        Section {
            if let load {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: Self.headline(load)).font(theme.type.rowTitle.monospacedDigit())
                        .foregroundStyle(theme.colors.label)
                    Text(verbatim: Self.detail(load)).font(theme.type.meta.monospacedDigit())
                        .foregroundStyle(theme.colors.label2)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("settings.perf.listload")
            } else {
                Text(verbatim: "No list load yet. Relaunch the app to measure a cold one.")
                    .foregroundStyle(theme.colors.label2)
            }
        } header: {
            Text(verbatim: "Last Workspaces List Load")
        } footer: {
            Text(verbatim: "From launch to the moment \u{201C}Updating\u{2026}\u{201D} goes. Developer \u{2192} Switches \u{2192} Workspaces Compression, Omit Empty and Slim Rows turn each part off to compare.")
        }
        .task {
            while !Task.isCancelled {
                let latest = WorkspaceListLoadRecorder.shared.lastCold() ?? WorkspaceListLoadRecorder.shared.loads().last
                if latest != load { load = latest }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    static func headline(_ load: WorkspaceListLoad) -> String {
        let total = load.totalMs.map { String(format: "%.1f s", $0 / 1000) } ?? "running"
        let biggest = load.biggestPhase.map { " \u{00B7} most in \($0.name) \(String(format: "%.1f s", $0.ms / 1000))" } ?? ""
        return "\(total) for \(load.rows.map(String.init) ?? "?") rows\(biggest)"
    }

    static func detail(_ load: WorkspaceListLoad) -> String {
        let wire = ByteCountFormatter.string(fromByteCount: Int64(load.wireBytes), countStyle: .file)
        let text = ByteCountFormatter.string(fromByteCount: Int64(load.bytes), countStyle: .file)
        let caps = load.capabilities.filter { $0 != .pages }.map { $0.rawValue.replacingOccurrences(of: "list-workspaces-", with: "") }
        return "\(load.kind.rawValue), \(load.network ?? "?") via \(load.path ?? "?") \u{00B7} \(load.pageCount) pages, "
            + "\(wire) on the wire (\(text) text) \u{00B7} \(caps.isEmpty ? "no compression or slim rows" : caps.joined(separator: ", "))"
    }
}
#endif
