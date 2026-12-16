#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// Settings → Connection → Status, the page's last section: for each connected Mac, the path its link
/// rides (Direct LAN, Tailnet, TURN relay, …), the round trip and the keystroke-to-echo latency. The page
/// that holds it reads the reports once a second while it shows (``AppStore/followLinkReports(every:)``).
///
/// With no Mac linked the section is absent, never a "not connected" line: a link state the person
/// can do nothing about stays quiet (cmuxterm-hq docs/handbook/connection-state-with-no-action-or-bound.md).
/// It appears as soon as a Mac's first report arrives.
struct LinkReportSection: View {
    let store: AppStore

    var body: some View {
        if !store.macLinkReport.isEmpty {
            Section {
                // visible-only: at most MacLinkReport.shownMacsCap rows (connected Macs, a handful).
                ForEach(macIDs, id: \.self) { macID in
                    if let report = store.macLinkReport[macID] {
                        LinkReportRows(macName: macName(macID), report: report, showsMacName: macIDs.count > 1)
                            .accessibilityIdentifier("settings.transport.connection.\(report.path.rawValue)")
                    }
                }
            } header: {
                // "Status": the page itself is Connection (TransportPage.title).
                Text(String(localized: "mobile.link.section", defaultValue: "Status", bundle: .module))
            } footer: {
                Text(String(localized: "mobile.link.footer", defaultValue: "A direct path reaches your Mac without a relay. A relay sends each keystroke through a server, which adds delay.", bundle: .module))
            }
        }
    }

    /// The connected Macs, by name, at most ``MacLinkReport/shownMacsCap``.
    private var macIDs: [String] {
        Array(store.macLinkReport.keys
            .sorted { macName($0).localizedStandardCompare(macName($1)) == .orderedAscending }
            .prefix(MacLinkReport.shownMacsCap))
    }

    private func macName(_ macID: String) -> String {
        store.teams.lazy.flatMap(\.macs).first(where: { $0.id == macID })?.name ?? String(localized: "Mac", bundle: .module)
    }
}

/// One Mac's rows: path, round trip, keystroke echo, the candidate pair, and what the link measured
/// under load, after a network change, in its checks, uploads and loss repair.
private struct LinkReportRows: View {
    let macName: String
    let report: MacLinkReport
    let showsMacName: Bool

    var body: some View {
        if showsMacName {
            Text(verbatim: macName)
                .font(theme.type.rowTitle)
                .foregroundStyle(theme.colors.label)
        }
        row(String(localized: "mobile.link.row.path", defaultValue: "Path", bundle: .module)) {
            HStack(spacing: 6) {
                Circle()
                    .fill(pathColor)
                    .frame(width: 8, height: 8)
                    .accessibilityHidden(true)
                Text(verbatim: report.path.title)
            }
        }
        row(String(localized: "mobile.link.row.roundTrip", defaultValue: "Round trip", bundle: .module)) {
            measured(report.rttMillis, median: report.rttP50Millis)
        }
        row(String(localized: "mobile.link.row.echo", defaultValue: "Keystroke echo", bundle: .module)) {
            if report.echoSamples > 0 {
                measured(report.echoMillis, median: report.echoP50Millis)
            } else {
                Text(verbatim: String(localized: "mobile.link.noEcho", defaultValue: "No keystrokes yet", bundle: .module))
            }
        }
        row(String(localized: "mobile.link.row.candidates", defaultValue: "Candidates", bundle: .module)) {
            Text(verbatim: [report.transportTitle, report.candidates].compactMap(\.self).joined(separator: " · "))
        }
        proofRows
    }

    /// What a transport change should move (``MacLinkReport/Proof``), each row only once the link has
    /// measured it: a link that never moved, uploaded or needed repair shows none of those rows.
    @ViewBuilder
    private var proofRows: some View {
        let proof = report.proof
        timed(String(localized: "mobile.link.row.inputRoundTrip", defaultValue: "Input round trip", bundle: .module), proof.inputRoundTrip)
        timed(String(localized: "mobile.link.row.busyRoundTrip", defaultValue: "Round trip under load", bundle: .module), proof.busyRoundTrip)
        timed(String(localized: "mobile.link.row.afterChange", defaultValue: "After a network change", bundle: .module), proof.afterPathChange)
        told(String(localized: "mobile.link.row.checks", defaultValue: "Link checks", bundle: .module), proof.checksLine)
        told(String(localized: "mobile.link.row.heldUpload", defaultValue: "Upload when backed up", bundle: .module), proof.heldUploadLine)
        told(String(localized: "mobile.link.row.peak", defaultValue: "Peak rate", bundle: .module), proof.peakLine)
        told(String(localized: "mobile.link.row.repair", defaultValue: "Loss repair", bundle: .module), proof.repairLine)
    }

    @ViewBuilder
    private func timed(_ title: String, _ timing: MacLinkReport.Proof.Timing) -> some View {
        if timing.samples > 0 {
            row(title) { measured(timing.millis, median: timing.p50Millis) }
        }
    }

    @ViewBuilder
    private func told(_ title: String, _ value: String?) -> some View {
        if let value {
            row(title) { Text(verbatim: value) }
        }
    }

    /// Green on a direct path, yellow on a relay, grey with none.
    private var pathColor: Color {
        if report.path.isDirect { return theme.colors.success.color }
        return report.path == .none ? theme.colors.label3.color : theme.colors.warning.color
    }

    private var measuring: String {
        String(localized: "mobile.link.measuring", defaultValue: "Measuring…", bundle: .module)
    }

    /// `9 ms (median 11 ms)` on one line when it fits beside the row's title, else `9 ms` over a smaller
    /// `median 11 ms` (a slow relay's three-digit times on a 6.3-inch phone); just `9 ms` with no
    /// median yet, Measuring… with nothing measured.
    @ViewBuilder
    private func measured(_ last: UInt32?, median: UInt32?) -> some View {
        if let last, let median {
            let now = MacLinkReport.millis(last)
            let mid = MacLinkReport.millis(median)
            ViewThatFits(in: .horizontal) {
                Text(verbatim: String(localized: "mobile.link.withMedian", defaultValue: "\(now) (median \(mid))", bundle: .module))
                    .lineLimit(1)
                VStack(alignment: .trailing, spacing: 1) {
                    Text(verbatim: now)
                    Text(verbatim: String(localized: "mobile.link.median", defaultValue: "median \(mid)", bundle: .module))
                        .font(theme.type.meta.monospacedDigit())
                }
            }
        } else if let value = last ?? median {
            Text(verbatim: MacLinkReport.millis(value))
        } else {
            Text(verbatim: measuring)
        }
    }

    private func row(_ title: String, @ViewBuilder value: () -> some View) -> some View {
        HStack(spacing: 12) {
            Text(verbatim: title)
                .foregroundStyle(theme.colors.label)
            Spacer(minLength: 8)
            value()
                .font(theme.type.body.monospacedDigit())
                .foregroundStyle(theme.colors.label2)
                .multilineTextAlignment(.trailing)
        }
        .accessibilityElement(children: .combine)
    }
}
#endif
