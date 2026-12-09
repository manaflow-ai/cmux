public import AppKit
import CmuxNextCompat
import CmuxNextDesign
import CmuxNextHomeModel

/// One account the Chief can act through (cmux issue 34263): Gmail or Google Calendar.
public struct HomeChiefConnection: Equatable, Sendable {
    public enum Provider: String, CaseIterable, Sendable {
        case gmail
        case googleCalendar = "google_calendar"
    }

    public enum State: Equatable, Sendable {
        case signedOut
        case unavailable
        case notConnected
        case pending
        case connected(account: String)
        case needsReauth
    }

    public var provider: Provider
    public var state: State
    /// The person made this connection, so Disconnect may revoke it.
    public var canDisconnect: Bool
    /// A Connect or Disconnect of it is running.
    public var working: Bool

    public init(provider: Provider, state: State, canDisconnect: Bool, working: Bool) {
        self.provider = provider
        self.state = state
        self.canDisconnect = canDisconnect
        self.working = working
    }

    public var title: String { view?.title ?? "" }

    /// The trailing status words.
    public var status: String { view?.status ?? "" }

    /// The gesture the row's link runs, or nil when it shows none.
    public var action: Action? { view?.action }

    public enum Action: String, Equatable, Sendable, Decodable {
        case connect, reconnect, disconnect
    }

    /// Rust's `chief_settings.connectionsView` for this row alone.
    private var view: ChiefConnectionsView.Row? { ChiefConnectionsView.read([self], failed: false)?.rows.first }
}

/// cmux-home-rules `chief_settings.connectionsView`: what the Connections section shows for its rows.
nonisolated struct ChiefConnectionsView: Decodable, Equatable {
    struct Row: Decodable, Equatable {
        var provider: String
        var title: String
        var status: String
        var offered: Bool
        var action: HomeChiefConnection.Action?
        var actionTitle: String?
        var connect: Bool?
    }
    var rows: [Row]
    var failureShown: Bool
    var groupHidden: Bool
    var hidden: Bool

    private struct Request: Encodable {
        struct Wire: Encodable {
            var provider: String
            var state: State
            var canDisconnect: Bool
            var working: Bool
        }
        struct State: Encodable {
            var kind: String
            var account: String?
        }
        struct Strings: Encodable {
            var gmail: String, calendar: String, signedOut: String, unavailable: String, notConnected: String
            var pending: String, needsReauth: String, connect: String, reconnect: String, disconnect: String
        }
        var rows: [Wire]
        var failed: Bool
        var strings: Strings
    }

    /// The rules' answer for `rows` (nil when they fail: the section keeps what it drew).
    @MainActor
    static func read(_ rows: [HomeChiefConnection], failed: Bool) -> ChiefConnectionsView? {
        let wire = rows.map { row -> Request.Wire in
            let state: Request.State = switch row.state {
            case .signedOut: .init(kind: "signedOut")
            case .unavailable: .init(kind: "unavailable")
            case .notConnected: .init(kind: "notConnected")
            case .pending: .init(kind: "pending")
            case .connected(let account): .init(kind: "connected", account: account)
            case .needsReauth: .init(kind: "needsReauth")
            }
            return .init(provider: row.provider.rawValue, state: state, canDisconnect: row.canDisconnect, working: row.working)
        }
        let strings = Request.Strings(
            gmail: HomeEngineStrings.connectionGmail, calendar: HomeEngineStrings.connectionCalendar,
            signedOut: HomeEngineStrings.connectionSignedOut, unavailable: HomeEngineStrings.connectionUnavailable,
            notConnected: HomeEngineStrings.connectionNotConnected, pending: HomeEngineStrings.connectionPending,
            needsReauth: HomeEngineStrings.connectionNeedsReauth, connect: HomeEngineStrings.connectionConnect,
            reconnect: HomeEngineStrings.connectionReconnect, disconnect: HomeEngineStrings.connectionDisconnect)
        return try? HomeRules.call("chief_settings.connectionsView", Request(rows: wire, failed: failed, strings: strings))
    }
}

/// The Chief Settings card's Connections section (cmux issue 34263): Gmail and Google Calendar, each
/// with its account and a Connect or Disconnect link. The list reloads when the card opens and
/// follows the app's connection model while it is open.
@MainActor
public final class HomeChiefConnectionsSection: NSStackView {
    public struct Source {
        /// The rows, read under observation so a finished connect shows at once.
        public var rows: @MainActor @Sendable () -> (rows: [HomeChiefConnection], failed: Bool)
        /// Reads the account's connections again (the card opened).
        public var refresh: @MainActor () -> Void
        /// Connect (`connect` true) or disconnect `provider`.
        public var act: @MainActor (_ provider: HomeChiefConnection.Provider, _ connect: Bool) -> Void

        public init(rows: @escaping @MainActor @Sendable () -> (rows: [HomeChiefConnection], failed: Bool),
                    refresh: @escaping @MainActor () -> Void,
                    act: @escaping @MainActor (HomeChiefConnection.Provider, Bool) -> Void) {
            self.rows = rows
            self.refresh = refresh
            self.act = act
        }
    }

    /// Set by the app; nil keeps the section hidden.
    public var source: Source? {
        didSet { if isOpen { open() } else { isHidden = source == nil } }
    }

    var onResize: () -> Void = {}
    private(set) var shown: [HomeChiefConnection] = []
    private var isOpen = false
    private var watch: Task<Void, Never>?
    private var rowViews: [HomeChiefConnection.Provider: (row: NSView, status: ThemedLabel, link: HomeChiefQuietActionButton)] = [:]
    /// The rows' flat V3 list: borderless at rest with quiet row hover fills.
    private let group = NSStackView()
    private let failure = HomeChiefSettingsView.footnote(HomeEngineStrings.connectionFailed)

    public init() {
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 2
        setAccessibilityIdentifier("cmux.home.chief.connections")
        let header = HomeChiefMicroHeader(HomeEngineStrings.connectionsSection)
        addFull(header)
        group.orientation = .vertical
        group.alignment = .leading
        group.spacing = 2
        addFull(group)
        for provider in HomeChiefConnection.Provider.allCases {
            let title = ThemedLabel(labelWithString: (provider == .gmail ? HomeEngineStrings.connectionGmail : HomeEngineStrings.connectionCalendar))
            title.font = Typography.body
            title.ink = .primary
            let status = ThemedLabel(labelWithString: "")
            status.font = Typography.system(size: TypeScale.caption, weight: TypeScale.regular)
            status.ink = .secondary
            status.lineBreakMode = .byTruncatingMiddle
            status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let labels = NSStackView(views: [title, status])
            labels.orientation = .vertical
            labels.alignment = .leading
            labels.spacing = 1
            labels.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let link = HomeChiefQuietActionButton(title: HomeEngineStrings.connectionConnect, target: self, action: #selector(linked(_:)))
            link.identifier = NSUserInterfaceItemIdentifier(provider.rawValue)
            link.setAccessibilityIdentifier("cmux.home.chief.connection.\(provider.rawValue)")
            let row = HomeChiefQuietRowView(leading: labels, trailing: link, minHeight: 36)
            group.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: group.widthAnchor).isActive = true
            rowViews[provider] = (row, status, link)
        }
        failure.ink = .danger
        failure.preferredMaxLayoutWidth = HomeChiefSettingsView.width - 2 * HomeChiefSettingsView.inset - 16
        failure.isHidden = true
        addFull(HomeChiefQuietRowView.inset(failure, horizontal: 8, top: 2, bottom: 2, hidden: true))
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private func addFull(_ view: NSView) {
        view.translatesAutoresizingMaskIntoConstraints = false
        addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
    }

    /// The card opened: reload the list and follow it while the card is open.
    func open() {
        isOpen = true
        watch?.cancel()
        guard let source else {
            isHidden = true
            return
        }
        isHidden = false
        let rows = source.rows
        let (first, later) = ObservationStream.current { () -> Snapshot in
            let now = rows()
            return Snapshot(rows: now.rows, failed: now.failed)
        }
        show(first)
        // task-owner: the open card's connection watch; cancelled when the card closes
        watch = Task { [weak self] in
            for await snapshot in later { self?.show(snapshot) }
        }
        source.refresh()
    }

    func close() {
        isOpen = false
        watch?.cancel()
        watch = nil
    }

    struct Snapshot: Equatable, Sendable {
        var rows: [HomeChiefConnection]
        var failed: Bool
    }

    func show(_ snapshot: Snapshot) {
        shown = snapshot.rows
        guard let view = ChiefConnectionsView.read(snapshot.rows, failed: snapshot.failed) else { return }
        var resized = false
        for row in view.rows {
            guard let provider = HomeChiefConnection.Provider(rawValue: row.provider), let views = rowViews[provider] else { continue }
            // A service this account cannot use here (signed out, not offered) is left out, not listed as "Not available".
            if views.row.isHidden == row.offered {
                views.row.isHidden = !row.offered
                resized = true
            }
            views.status.stringValue = row.status
            views.status.isHidden = row.status.isEmpty
            views.status.toolTip = row.status
            if let title = row.actionTitle {
                views.link.actionTitle = title
                views.link.isDestructive = row.action == .disconnect
                views.link.isHidden = false
            } else {
                views.link.isHidden = true
            }
        }
        if failure.isHidden == view.failureShown { resized = true }
        failure.isHidden = !view.failureShown
        failure.superview?.isHidden = !view.failureShown
        // Nothing to connect and nothing failed: no Connections section at all.
        group.isHidden = view.groupHidden
        if isHidden != view.hidden, source != nil {
            isHidden = view.hidden
            resized = true
        }
        if resized { onResize() }
    }

    @objc private func linked(_ sender: NSButton) {
        guard let raw = sender.identifier?.rawValue, let provider = HomeChiefConnection.Provider(rawValue: raw),
              let row = shown.first(where: { $0.provider == provider }),
              let connect = ChiefConnectionsView.read([row], failed: false)?.rows.first?.connect else { return }
        source?.act(provider, connect)
    }
}
