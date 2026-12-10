#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import CmuxSpinner
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// The Workspaces empty state for an offline Mac (``MacOfflineCopy``), with Start cmux when that Mac's
/// standby helper is connected (PROTOCOL.md "Starting cmux from a phone"): the button, "Starting cmux on
/// {Mac}…" until the Mac comes online, or why it did not start, with Start cmux again only where that can help.
struct OfflineMacEmptyState: View {
    let store: AppStore
    let macID: String
    let macName: String
    let offline: MacOfflineCopy
    /// Drafts on this iPhone, offered under the state while the Mac is away (nil: none offered).
    var drafts: OfflineDraftsOffer?

    var body: some View {
        let phase = store.macStarts.phase(macID)
        if let copy = MacStartCopy(macName: macName, phase: phase), let start = store.startMac {
            switch phase {
            case .starting:
                VStack(spacing: 12) {
                    CmuxSpinner(role: .connecting)
                    Text(copy.title)
                        .font(theme.type.rowSubtitle)
                        .foregroundStyle(theme.colors.label2)
                        .multilineTextAlignment(.center)
                    if let message = copy.message {
                        Text(message)
                            .font(theme.type.rowSubtitle)
                            .foregroundStyle(theme.colors.label3)
                            .multilineTextAlignment(.center)
                    }
                }
                .padding(.horizontal, theme.metrics.sideMargin)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("workspaces.empty.starting")
            case .failed:
                EmptyState(symbol: "exclamationmark.circle", title: Self.key(copy.title), message: copy.message.map(Self.key),
                           primaryTitle: copy.action.map(Self.key), primary: { start(macID) },
                           secondaryTitle: drafts?.title, secondary: drafts?.open)
                    .accessibilityIdentifier("workspaces.empty.start-failed")
            case .available, .unavailable:
                EmptyState(symbol: "power", title: Self.key(copy.title), message: copy.message.map(Self.key),
                           primaryTitle: copy.action.map(Self.key), primary: { start(macID) },
                           secondaryTitle: drafts?.title, secondary: drafts?.open)
                    .accessibilityIdentifier("workspaces.empty.startable")
            }
        } else {
            EmptyState(symbol: offline.symbol, title: "\(offline.title)", message: "\(offline.message)",
                       secondaryTitle: drafts?.title, secondary: drafts?.open)
                .accessibilityIdentifier("workspaces.empty.offline")
        }
    }

    /// Text already localized (``MacStartCopy``), shown as it is.
    static func key(_ text: String) -> LocalizedStringKey { "\(text)" }
}

/// Start cmux under "Your Macs are offline" over kept rows: the button, the starting line, or why it did not start
/// (with Start cmux again only where that can help), for the one Mac whose standby helper is connected.
struct MacStartLine: View {
    let store: AppStore
    let macID: String
    let macName: String

    var body: some View {
        let phase = store.macStarts.phase(macID)
        if let copy = MacStartCopy(macName: macName, phase: phase), let start = store.startMac {
            VStack(spacing: 8) {
                if phase == .starting {
                    HStack(spacing: 8) {
                        CmuxSpinner(role: .connecting)
                        Text(copy.title)
                    }
                    .font(theme.type.rowSubtitle)
                    .foregroundStyle(theme.colors.label2)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("workspaces.asleep.starting")
                } else {
                    if case .failed = phase, let message = copy.message {
                        Text("\(copy.title). \(message)")
                            .font(theme.type.rowSubtitle)
                            .foregroundStyle(theme.colors.label2)
                            .multilineTextAlignment(.center)
                    }
                    if let action = copy.action {
                        let title = phase == .available ? String(localized: "Start cmux on \(macName)") : action
                        PrimaryCapsule(OfflineMacEmptyState.key(title), size: .inline) { start(macID) }
                            .accessibilityIdentifier("workspaces.asleep.start")
                    }
                }
            }
            .padding(.horizontal, theme.metrics.sideMargin)
        }
    }
}
#endif
