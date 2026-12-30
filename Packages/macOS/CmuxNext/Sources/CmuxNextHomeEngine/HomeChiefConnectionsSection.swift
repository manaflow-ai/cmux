public import AppKit
import CmuxNextCompat
import CmuxNextDesign
public import CmuxNextHomeModel

public typealias ChiefOnboardingSetup = CmuxNextHomeModel.ChiefOnboardingSetup
public typealias ChiefHarnessSetup = CmuxNextHomeModel.ChiefHarnessSetup
public typealias ChiefSignInStart = CmuxNextHomeModel.ChiefSignInStart
public typealias HomeChiefConnection = CmuxNextHomeModel.HomeChiefConnection

public extension HomeChiefConnection {
    var title: String { view?.title ?? "" }
    /// The trailing status words.
    var status: String { view?.status ?? "" }
    /// The gesture the row's link runs, or nil when it shows none.
    var action: Action? { view?.action }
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
    public typealias Source = HomeChiefConnectionsSource

    /// Set by the app; nil keeps the section hidden.
    public var source: Source? {
        didSet { if isOpen { open() } else { isHidden = source == nil } }
    }

    var onResize: () -> Void = {}
    private(set) var shown: [HomeChiefConnection] = []
    private var appliedSnapshot: Snapshot?
    private var appliedView: ChiefConnectionsView?
    private(set) var rulesReadCount = 0
    private(set) var rowWriteCount = 0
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
        if let appliedSnapshot, appliedSnapshot == snapshot, let cached = appliedView,
           group.isHidden == cached.groupHidden,
           failure.isHidden == !cached.failureShown,
           (source == nil || isHidden == cached.hidden) {
            return
        }
        shown = snapshot.rows
        rulesReadCount += 1
        guard let view = ChiefConnectionsView.read(snapshot.rows, failed: snapshot.failed) else { return }
        appliedSnapshot = snapshot
        appliedView = view
        var resized = false
        for row in view.rows {
            guard let provider = HomeChiefConnection.Provider(rawValue: row.provider), let views = rowViews[provider] else { continue }
            // A service this account cannot use here (signed out, not offered) is left out, not listed as "Not available".
            if views.row.isHidden == row.offered {
                views.row.isHidden = !row.offered
                resized = true
                rowWriteCount += 1
            }
            if views.status.stringValue != row.status { views.status.stringValue = row.status; rowWriteCount += 1 }
            let statusHidden = row.status.isEmpty
            if views.status.isHidden != statusHidden { views.status.isHidden = statusHidden; rowWriteCount += 1 }
            if views.status.toolTip != row.status { views.status.toolTip = row.status }
            if let title = row.actionTitle {
                if views.link.actionTitle != title { views.link.actionTitle = title; rowWriteCount += 1 }
                let destructive = row.action == .disconnect
                if views.link.isDestructive != destructive { views.link.isDestructive = destructive; rowWriteCount += 1 }
                if views.link.isHidden { views.link.isHidden = false; rowWriteCount += 1 }
            } else if !views.link.isHidden {
                views.link.isHidden = true
                rowWriteCount += 1
            }
        }
        let failureHidden = !view.failureShown
        if failure.isHidden != failureHidden {
            failure.isHidden = failureHidden
            resized = true
            rowWriteCount += 1
        }
        if failure.superview?.isHidden != failureHidden { failure.superview?.isHidden = failureHidden }
        // Nothing to connect and nothing failed: no Connections section at all.
        if group.isHidden != view.groupHidden { group.isHidden = view.groupHidden; rowWriteCount += 1 }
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
