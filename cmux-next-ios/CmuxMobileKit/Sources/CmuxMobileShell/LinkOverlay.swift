#if os(iOS) && DEBUG
import CmuxMobileDesign
import CmuxMobileModel
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// DEV `debug.linkOverlay` (``DevSwitches``): a small card over every screen with each connected Mac's
/// path, round trip and keystroke echo, the same reports as Settings → Transport → Connection. It never
/// takes a touch, and reads the reports only while it shows.
struct LinkOverlayHost: ViewModifier {
    let store: AppStore
    @AppStorage(MacLinkReport.overlaySwitchKey) private var overlaySwitch: String?

    func body(content: Content) -> some View {
        content.overlay(alignment: .topTrailing) {
            if overlaySwitch == "on" {
                // Under the top bar's row of 44 pt buttons, so it never hides a control or a title.
                LinkOverlay(store: store)
                    .padding(.top, theme.metrics.glassButton + 10)
                    .padding(.trailing, 8)
                    .allowsHitTesting(false)
                    .ignoresSafeArea(.keyboard)
            }
        }
    }

    /// A fixed link report for captures of Settings → Transport → Connection and this overlay
    /// (`-cmux-mobile-link-report-demo turn`): a path name, `fresh` (linked, nothing measured yet) or
    /// `two` (a second Mac on TURN beside one on the LAN). Never a real link's numbers.
    @MainActor
    static func applyLaunchDemo(_ demo: String, to store: AppStore) {
        let macs = store.activeTeam?.macs ?? []
        switch demo {
        case "fresh":
            if let mac = macs.first {
                store.macLinkReport[mac.id] = MacLinkReport(transport: "wireguard", path: .directLAN,
                                                            localCandidate: "host", remoteCandidate: "host")
            }
        case "two":
            for (mac, path) in zip(macs, [MacLinkReport.Path.directLAN, .turn]) { store.macLinkReport[mac.id] = .demo(path) }
        default:
            if let mac = macs.first, let path = MacLinkReport.Path(rawValue: demo) { store.macLinkReport[mac.id] = .demo(path) }
        }
    }
}

/// The overlay's card: one block per connected Mac (its name only when there are several).
private struct LinkOverlay: View {
    let store: AppStore

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if store.macLinkReport.isEmpty {
                pathLine(.none, transport: nil)
            } else {
                // visible-only: at most MacLinkReport.shownMacsCap rows (connected Macs, a handful).
                ForEach(Array(store.macLinkReport.keys.sorted().prefix(MacLinkReport.shownMacsCap)), id: \.self) { macID in
                    if let report = store.macLinkReport[macID] {
                        VStack(alignment: .leading, spacing: 1) {
                            if store.macLinkReport.count > 1 {
                                Text(verbatim: store.teams.lazy.flatMap(\.macs).first(where: { $0.id == macID })?.name ?? macID)
                                    .fontWeight(.semibold)
                                    .lineLimit(1)
                            }
                            pathLine(report.path, transport: report.transportTitle)
                            Text(verbatim: report.overlayLine)
                                .foregroundStyle(theme.colors.label2)
                        }
                    }
                }
            }
        }
        .font(.caption2.monospacedDigit())
        .foregroundStyle(theme.colors.label)
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(.regularMaterial, in: .rect(cornerRadius: 10))
        // A hairline and a soft shadow: the material alone is near white on a white page.
        .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(theme.colors.separator.color, lineWidth: 0.5) }
        .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("debug.linkOverlay")
        .task { await store.followLinkReports() }
    }

    private func pathLine(_ path: MacLinkReport.Path, transport: String?) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(path.isDirect ? theme.colors.success.color : path == .none ? theme.colors.label3.color : theme.colors.warning.color)
                .frame(width: 6, height: 6)
            Text(verbatim: path.title).fontWeight(.semibold)
            if let transport {
                Text(verbatim: transport).foregroundStyle(theme.colors.label2)
            }
        }
    }
}
#endif
