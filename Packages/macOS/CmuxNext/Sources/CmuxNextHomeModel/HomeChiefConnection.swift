import Foundation

/// One account the Chief can act through (cmux issue 34263): Gmail or Google Calendar.
public nonisolated struct HomeChiefConnection: Equatable, Sendable {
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

    public enum Action: String, Equatable, Sendable, Decodable {
        case connect, reconnect, disconnect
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
}

/// Data and gestures backing the Chief Settings card's Connections section (cmux issue 34263).
public struct HomeChiefConnectionsSource {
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
