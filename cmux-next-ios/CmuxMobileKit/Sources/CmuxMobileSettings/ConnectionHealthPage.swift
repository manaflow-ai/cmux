#if os(iOS)
import Charts
import CmuxMobileDesign
import CmuxMobileModel
import CmuxSpinner
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// Settings → Connection Health: personal iOS↔Mac reliability, RTT charts, path mix,
/// and recent reconnect/drop timeline for the signed-in account.
struct ConnectionHealthPage: View {
    let store: AppStore
    let directory: (any SettingsDeviceDirectory)?
    @State private var window = "24h"
    @State private var state: SettingsLoad<SettingsConnectivityHealth> = .loading
    @Environment(\.openURL) private var openURL

    private static let windows = ["1h", "24h", "7d", "14d"]

    var body: some View {
        List {
            Section {
                Picker(
                    String(localized: "mobile.connectivity.window", defaultValue: "Time window", bundle: .module),
                    selection: $window
                ) {
                    ForEach(Self.windows, id: \.self) { value in
                        Text(verbatim: value).tag(value)
                    }
                }
                .pickerStyle(.segmented)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
            }

            switch state {
            case .loading:
                Section {
                    CmuxMobileGutterRow {
                        CmuxSpinner()
                    } content: {
                        Text(String(localized: "mobile.connectivity.loading", defaultValue: "Loading connection health", bundle: .module))
                            .foregroundStyle(theme.colors.label2)
                    }
                }
            case .failed(let message):
                Section {
                    SettingsLoadError(message: message) { Task { await load() } }
                }
            case .loaded(let health) where !health.hasData:
                Section {
                    Text(String(localized: "mobile.connectivity.empty", defaultValue: "No connection telemetry recorded in this window yet.", bundle: .module))
                        .font(theme.type.meta)
                        .foregroundStyle(theme.colors.label2)
                        .cmuxMobileTextColumn()
                }
            case .loaded(let health):
                summarySection(health.totals)
                rttChartSection(health.buckets)
                pathMixSection(health.totals.pathMix)
                if !health.macs.isEmpty {
                    macsSection(health.macs)
                }
                if !health.events.isEmpty {
                    eventsSection(health.events, macs: health.macs)
                }
            }

            Section {
                Button {
                    if let url = URL(string: "https://cmux.com/dashboard/connectivity") {
                        openURL(url)
                    }
                } label: {
                    HStack {
                        SettingsLabel(
                            verbatim: String(localized: "mobile.connectivity.openWebDashboard", defaultValue: "Open Web Dashboard", bundle: .module),
                            symbol: "arrow.up.right.square"
                        )
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(theme.colors.label3)
                    }
                }
                .accessibilityIdentifier("settings.connectionHealth.webDashboard")
            }
        }
        .settingsPage(LocalizedStringKey(String(localized: "mobile.connectivity.title", defaultValue: "Connection Health", bundle: .module)))
        .task(id: window) { await load() }
        .refreshable { await load() }
    }

    @ViewBuilder
    private func summarySection(_ totals: SettingsConnectivityHealth.Totals) -> some View {
        Section {
            metricRow(
                String(localized: "mobile.connectivity.connectSuccess", defaultValue: "Connect success", bundle: .module),
                value: totals.connectSuccessRate.map { String(format: "%.1f%%", $0 * 100) } ?? "—"
            )
            metricRow(
                String(localized: "mobile.connectivity.shortDrops", defaultValue: "Short-lived drops", bundle: .module),
                value: "\(totals.shortLivedDrops) / \(totals.linkDrops)"
            )
            metricRow(
                String(localized: "mobile.connectivity.setupLatency", defaultValue: "Setup latency (p50 / p95)", bundle: .module),
                value: "\(fmtMs(totals.setupP50Ms)) / \(fmtMs(totals.setupP95Ms))"
            )
            metricRow(
                String(localized: "mobile.connectivity.tunnelRTT", defaultValue: "Tunnel RTT (p50 / p95)", bundle: .module),
                value: "\(fmtMs(totals.rttP50Ms)) / \(fmtMs(totals.rttP95Ms))"
            )
            metricRow(
                String(localized: "mobile.connectivity.signalingDrops", defaultValue: "Signaling drops", bundle: .module),
                value: "\(totals.signalingDrops) · \(totals.silentReaps)"
            )
            metricRow(
                String(localized: "mobile.connectivity.roamsAndStandby", defaultValue: "Roams & standby recovery", bundle: .module),
                value: "\(totals.roams) · \(totals.standbyPromotes)"
            )
        } header: {
            Text(String(localized: "mobile.connectivity.summary", defaultValue: "Summary", bundle: .module))
        }
    }

    @ViewBuilder
    private func rttChartSection(_ buckets: [SettingsConnectivityHealth.Bucket]) -> some View {
        let points = buckets.filter { $0.rttP50Ms != nil || $0.rttP95Ms != nil }
        if !points.isEmpty {
            Section {
                Chart {
                    ForEach(points) { bucket in
                        let date = Date(timeIntervalSince1970: Double(bucket.ts) / 1000)
                        if let p50 = bucket.rttP50Ms {
                            LineMark(
                                x: .value("Time", date),
                                y: .value("RTT p50", p50),
                                series: .value("Series", "p50")
                            )
                            .foregroundStyle(.green)
                        }
                        if let p95 = bucket.rttP95Ms {
                            LineMark(
                                x: .value("Time", date),
                                y: .value("RTT p95", p95),
                                series: .value("Series", "p95")
                            )
                            .foregroundStyle(.orange)
                            .lineStyle(StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                        }
                    }
                }
                .chartYAxisLabel("ms")
                .frame(height: 150)
                .padding(.vertical, 6)
            } header: {
                Text(String(localized: "mobile.connectivity.latencyChart", defaultValue: "Latency over time", bundle: .module))
            }
        }
    }

    @ViewBuilder
    private func pathMixSection(_ pathMix: [String: Int]) -> some View {
        let rows: [(label: String, count: Int, color: Color)] = [
            ("Direct", pathMix["direct"] ?? 0, .green),
            ("TURN", pathMix["turn"] ?? 0, .blue),
            ("TURN TLS", pathMix["turn_tls"] ?? 0, .purple),
            ("HTTPS Relay", pathMix["https_relay"] ?? 0, .orange),
        ].filter { $0.count > 0 }
        let total = rows.reduce(0) { $0 + $1.count }
        if total > 0 {
            Section {
                Chart(rows, id: \.label) { row in
                    BarMark(
                        x: .value("Samples", row.count),
                        y: .value("Path", row.label)
                    )
                    .foregroundStyle(row.color)
                    .annotation(position: .trailing) {
                        Text(verbatim: "\(Int((Double(row.count) / Double(total) * 100).rounded()))%")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(theme.colors.label2)
                    }
                }
                .frame(height: CGFloat(max(80, rows.count * 34)))
                .padding(.vertical, 4)
            } header: {
                Text(String(localized: "mobile.connectivity.pathMix", defaultValue: "Path mix", bundle: .module))
            }
        }
    }

    @ViewBuilder
    private func macsSection(_ macs: [SettingsConnectivityHealth.MacHealth]) -> some View {
        Section {
            ForEach(macs) { mac in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(mac.online ? Color.green : Color.secondary.opacity(0.5))
                                .frame(width: 8, height: 8)
                            Text(verbatim: mac.name).font(theme.type.rowTitle)
                        }
                        Text(verbatim: "\(mac.lastPath ?? "—") · \(fmtMs(mac.rttP50Ms)) · \(mac.drops) drops")
                            .font(theme.type.meta)
                            .foregroundStyle(theme.colors.label2)
                    }
                    Spacer()
                }
            }
        } header: {
            Text(String(localized: "mobile.connectivity.macs", defaultValue: "Your Macs", bundle: .module))
        }
    }

    @ViewBuilder
    private func eventsSection(_ events: [SettingsConnectivityHealth.EventItem],
                               macs: [SettingsConnectivityHealth.MacHealth]) -> some View {
        let names = Dictionary(uniqueKeysWithValues: macs.map { ($0.deviceId, $0.name) })
        Section {
            ForEach(events.prefix(25)) { item in
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(verbatim: item.kind)
                            .font(.caption.monospaced().weight(.semibold))
                        Spacer()
                        Text(Date(timeIntervalSince1970: Double(item.ts) / 1000), style: .time)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(theme.colors.label3)
                    }
                    let subtitle = [
                        item.macDeviceId.flatMap { names[$0] },
                        item.path,
                        item.setupMs.map { "\($0) ms setup" },
                        item.durationMs.map { "\($0) ms" },
                        item.detail,
                    ].compactMap { $0 }.joined(separator: " · ")
                    if !subtitle.isEmpty {
                        Text(verbatim: subtitle)
                            .font(theme.type.meta)
                            .foregroundStyle(theme.colors.label2)
                            .lineLimit(2)
                    }
                }
                .padding(.vertical, 2)
            }
        } header: {
            Text(String(localized: "mobile.connectivity.recentEvents", defaultValue: "Recent events", bundle: .module))
        }
    }

    private func metricRow(_ label: String, value: String) -> some View {
        HStack {
            Text(verbatim: label).font(theme.type.rowTitle)
            Spacer(minLength: 8)
            Text(verbatim: value)
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(theme.colors.label2)
        }
    }

    private func fmtMs(_ value: Int?) -> String {
        value.map { "\($0) ms" } ?? "—"
    }

    private func load() async {
        guard let directory else {
            state = .loaded(SettingsConnectivityHealth(window: window, totals: .init(), macs: [], buckets: [], events: []))
            return
        }
        if case .loaded = state {} else { state = .loading }
        do {
            state = .loaded(try await directory.connectivityHealth(window: window, macDeviceId: nil))
        } catch is CancellationError {
        } catch {
            state = .failed(String(localized: "mobile.connectivity.loadFailed", defaultValue: "Couldn't load connection health. Pull to retry.", bundle: .module))
        }
    }
}
#endif
