#if os(iOS)
import CmuxSpinner
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// The global connection banner states (SPEC 7.4).
public struct ConnectionBannerState: Sendable, Hashable {
    public let symbol: String?
    public let showsSpinner: Bool
    public let text: String
    /// A second line, smaller, for what to do next (pairing: where the Mac asks).
    public var detail: String? = nil
    public var offersRetry = false
    /// The action button's title when it is not "Retry" (signed out: "Sign in").
    public var actionTitle: String? = nil
    /// Stable identity so two Macs with the same state still refresh the banner.
    public var identity: String? = nil
    /// The toast's accessibility identifier, for a page's own line (``page(_:symbol:spinner:id:action:)``).
    public var elementID: String? = nil
    /// Its button's accessibility identifier (nil: `connection.retry` or `connection.action`).
    public var actionID: String? = nil
    /// A reconnect the link keeps trying on its own: shown only once the link has been down for
    /// ``LinkNoticeGrace/delay``. A hard failure (offline, signed out, a refusal) never waits.
    public var waitsOutGrace = false
    /// Which banner this is, as one fixed word (the session timeline's `state`): never the text, which names a Mac.
    public var kindCode = "page"

    public static func reconnecting(to mac: String, identity: String? = nil) -> Self {
        Self(symbol: nil, showsSpinner: true, text: "Reconnecting…", identity: identity ?? mac, waitsOutGrace: true, kindCode: "reconnecting")
    }
    public static let offline = Self(symbol: "wifi.slash", showsSpinner: false, text: "Offline", offersRetry: true, kindCode: "offline")
    /// A list or page whose rows stay on screen while it reads again: "Updating…" in the same top
    /// toast as "Reconnecting…", with nothing to tap (Aziz, 2026-12-05: "the updating chip below is
    /// redundant ui. we already have a toast in the app that's also used in chief and says
    /// "Reconnecting", so we should use that same toast as well when updating is happening").
    /// A screen shows it only once the read has run for ``QuietStatusGate/threshold`` (a quick
    /// refresh shows nothing), never while a pull to refresh's wheel turns, and only when no
    /// connection state applies: "Reconnecting…", "Offline" and the rest win (one toast at a time).
    /// `id` is the toast's accessibility identifier (`home.updating`, `workspaces.updating`).
    public static func updating(id: String, identity: String? = nil) -> Self {
        Self(symbol: nil, showsSpinner: true, text: String(localized: "Updating…"), identity: identity ?? id, elementID: id, kindCode: "updating")
    }
    /// The focused Mac is offline. `why`: the Mac's own reason, when it said one (`MacOfflineReason`'s
    /// short words and symbol: "Asleep" under the moon, "cmux isn't open"); else "Offline" under the moon.
    public static func macOffline(_ mac: String, identity: String? = nil, why: (text: String, symbol: String)? = nil) -> Self {
        Self(symbol: why?.symbol ?? "moon.zzz", showsSpinner: false, text: why?.text ?? "Offline", offersRetry: true, identity: identity ?? mac, kindCode: "mac_offline")
    }
    public static let connected = Self(symbol: "checkmark", showsSpinner: false, text: "Connected", kindCode: "connected")
    /// The first dial since launch: it never connected, so not "Reconnecting".
    public static func connecting(to mac: String, identity: String? = nil) -> Self {
        Self(symbol: nil, showsSpinner: true, text: "Connecting…", identity: identity ?? mac, waitsOutGrace: true, kindCode: "connecting")
    }
    /// The account's session was revoked: nothing reconnects until the person
    /// signs in again, which the banner's one button starts.
    public static let signedOut = Self(symbol: "person.crop.circle.badge.exclamationmark", showsSpinner: false,
                                       text: String(localized: "This device was signed out. Sign in again"),
                                       offersRetry: true, actionTitle: String(localized: "Sign in"), kindCode: "signed_out")
    /// The Mac is connected but a list did not load (Home's last read failed): Retry reads again.
    public static func refreshFailed(identity: String? = nil) -> Self {
        Self(symbol: ToastSymbol.warning, showsSpinner: false, text: String(localized: "Couldn't refresh"),
             offersRetry: true, identity: identity, kindCode: "refresh_failed")
    }
    public static let connectionFailed = Self(symbol: ToastSymbol.warning, showsSpinner: false, text: "Offline", offersRetry: true, kindCode: "connection_failed")
    /// An application failure distinct from connection state.
    public static func failed(_ text: String, identity: String? = nil) -> Self {
        Self(symbol: ToastSymbol.warning, showsSpinner: false, text: text, identity: identity)
    }

    /// A page's own line in its screen's top toast (``PageNotice``): a terminal's connection, a send
    /// that did not go, an attachment that failed. `id` keeps the line's accessibility identifier;
    /// `action` is its one button (a nil title reads "Retry").
    public static func page(_ text: String, symbol: String? = nil, spinner: Bool = false, id: String,
                            action: (title: String?, id: String)? = nil) -> Self {
        Self(symbol: spinner ? nil : symbol, showsSpinner: spinner, text: text, offersRetry: action != nil,
             actionTitle: action?.title, identity: id, elementID: id, actionID: action?.id)
    }

    /// Gives a banner a stable owner without changing its copy. The owner keeps
    /// dismissal scoped to the Mac that produced the banner.
    public func identified(_ identity: String?) -> Self {
        var copy = self
        copy.identity = identity
        return copy
    }
    /// The Mac asks "Allow … to connect?" for this phone
    /// (verify/phone-approvals.md): a notification, a Dock bounce and
    /// Settings → Mobile on a Mac with #20491, only a cmux dialog on an older
    /// one. "Look for cmux" is true for both.
    public static func waitingForPairing(on mac: String, identity: String? = nil) -> Self {
        Self(symbol: "lock.shield", showsSpinner: true, text: String(localized: "Approve this \(CmuxMobileDevice.name) on \(mac)"),
             detail: String(localized: "Look for cmux on your Mac"), identity: identity ?? mac)
    }
    /// The same after the phone replaced an unreadable stored key.
    public static func waitingForPairingAfterNewKeys(on mac: String, identity: String? = nil) -> Self {
        Self(symbol: "lock.shield", showsSpinner: true, text: String(localized: "Approve this \(CmuxMobileDevice.name) again on \(mac)"),
             detail: String(localized: "Its keys were reset. Look for cmux on your Mac."), identity: identity ?? mac)
    }
}

/// Glass banner, `footnote` semibold: a 36 pt capsule when it fits on one
/// line, else a wrapped card (the corner radius of a card), with the action
/// under the text at accessibility sizes. Use `.cmuxMobileBanner(_:)` to place
/// it under the toolbar with the `snappy` enter/exit.
public struct ConnectionBanner: View {
    let state: ConnectionBannerState

    let retry: (() -> Void)?
    @Environment(\.dynamicTypeSize) private var typeSize

    public init(_ state: ConnectionBannerState, retry: (() -> Void)? = nil) {
        self.state = state
        self.retry = retry
    }

    public var body: some View {
        // One line when it fits; a long message (signed out) or a large text
        // size wraps instead of clipping.
        ViewThatFits(in: .horizontal) {
            if state.detail == nil { oneLine }
            wrapped
        }
        .font(theme.type.meta.weight(.semibold))
        .foregroundStyle(theme.colors.label)
        // A banner over the list: readable, never a wall of text.
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        .padding(.horizontal, 16)
        .accessibilityElement(children: action != nil ? .contain : .combine)
        .accessibilityAddTraits(.updatesFrequently)
        .modifier(BannerIdentifier(id: state.elementID ?? "connection.banner"))
    }

    private var action: (() -> Void)? { state.offersRetry ? retry : nil }

    private var oneLine: some View {
        HStack(spacing: 8) {
            leading
            Text(state.text).lineLimit(1)
            if let action {
                Text("·").accessibilityHidden(true)
                actionButton(action)
            }
        }
        .fixedSize()
        .padding(.horizontal, 14)
        .frame(minHeight: 36)
        .cmuxMobileGlassEffect(.regular, in: .rect(cornerRadius: 18, style: .continuous))
    }

    private var wrapped: some View {
        let stacked = typeSize.isAccessibilitySize
        return VStack(alignment: .leading, spacing: 6) {
            // The button centers against the whole text block, never pinned to its first line
            // (Aziz, 2026-12-17); the symbol stays on the first line's baseline.
            HStack(alignment: .center, spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    leading
                    VStack(alignment: .leading, spacing: 1) {
                        Text(state.text)
                        if let detail = state.detail {
                            // Two lines: what to do, then where (the Mac's notification).
                            Text(detail)
                                .font(theme.type.meta)
                                .foregroundStyle(theme.colors.label2)
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                if let action, !stacked {
                    Text("·").accessibilityHidden(true)
                    actionButton(action).fixedSize()
                }
            }
            if let action, stacked { actionButton(action) }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .frame(minHeight: 36)
        .cmuxMobileGlassEffect(.regular, in: .rect(cornerRadius: theme.metrics.cardRadius, style: .continuous))
    }

    @ViewBuilder private var leading: some View {
        if state.showsSpinner {
            CmuxSpinner(role: .connecting).controlSize(.small)
        } else if let symbol = state.symbol {
            ToastSymbolImage(symbol)
        }
    }

    private func actionButton(_ action: @escaping () -> Void) -> some View {
        Button(state.actionTitle ?? String(localized: "Retry"), action: action)
            .buttonStyle(.cmuxPressFill)
            .accessibilityIdentifier(state.actionID ?? (state.actionTitle == nil ? "connection.retry" : "connection.action"))
    }
}

/// A page's line keeps its own accessibility identifier; a connection banner is `connection.banner`
/// (WorkspacesLargeTypeUITests measures it against the list under it).
private struct BannerIdentifier: ViewModifier {
    let id: String?

    func body(content: Content) -> some View {
        if let id { content.accessibilityIdentifier(id) } else { content }
    }
}

/// A page's own status for its screen's top toast (Aziz, 2026-12-04: "no reconnecting or
/// mini-notifications should appear here in the composer bar, move everything to the top
/// overlaying toast"): what it says (``ConnectionBannerState/page(_:symbol:spinner:id:action:)``),
/// its one button's action, and what a dismissal clears (nil: it only hides until it changes).
/// Shown by ``ConnectionToast``; never in a dock, so the composer and key row keep their height.
public struct PageNotice {
    public var state: ConnectionBannerState
    public var action: (() -> Void)?
    public var dismiss: (() -> Void)?

    public init(_ state: ConnectionBannerState, action: (() -> Void)? = nil, dismiss: (() -> Void)? = nil) {
        self.state = state
        self.action = action
        self.dismiss = dismiss
    }
}
#endif
