public import Observation

/// The way in to one of the person's own Macs, asked for again at every connection: the one place that
/// knows which carrier reaches it. Today that is this Mac's acpmux, over one line: the route it keeps for
/// that Mac (`_acpmux/machine_routes`), then the probe (`_acpmux/machine_route_probe`), which that Mac
/// answers from its person's consent.
///
/// A probe that Mac has not allowed puts its ask on that Mac's screen, so after such a refusal a retry
/// (a timer, a wake, an app activation) refuses here and asks nothing. Only a person's Open or Reconnect
/// (``personAsked()``) asks again. Any other refusal may pass, so a retry asks again.
@MainActor @Observable
public final class JoinedMacRoute {
    /// Why the last ask got no way in; nil while nothing refused.
    public private(set) var refusal: JoinedDialAnswer?

    @ObservationIgnored private let peer: String
    @ObservationIgnored private let line: @MainActor () async -> (any JoinedDialLine)?
    /// The way in an Open just got, for the connection it starts.
    @ObservationIgnored private var primed: String?

    /// - Parameters:
    ///   - peer: The Mac's daemon id (``ServerReach/JoinedMac/peer``).
    ///   - line: A new line, or nil when no acpmux answers.
    public init(peer: String, line: @escaping @MainActor () async -> (any JoinedDialLine)?) {
        self.peer = peer
        self.line = line
    }

    /// A person asked for this Mac: the next connection asks it again, whatever it answered before.
    public func personAsked() { refusal = nil }

    /// The next connection takes `socket`, which an Open just got, instead of asking a second time.
    public func prime(_ socket: String) {
        refusal = nil
        primed = socket
    }

    /// The socket of a way in, for one connection.
    /// - Throws: ``JoinedRouteRefused`` with the answer.
    public func socket() async throws(JoinedRouteRefused) -> String {
        if let ready = primed {
            primed = nil
            return ready
        }
        if let refusal, refusal.waitsForPerson { throw JoinedRouteRefused(answer: refusal) }
        do throws(JoinedRouteRefused) {
            let found = try await Self.ask(line, platform: "macos") { [peer] routes in routes.first { $0["daemonId"] as? String == peer } }
            refusal = nil
            return found.socket
        } catch {
            refusal = error.answer
            throw error
        }
    }

    /// One ask: the route `pick` chooses, probed.
    static func ask(_ line: @MainActor () async -> (any JoinedDialLine)?, platform: String?,
                    pick: @MainActor ([[String: Any]]) -> [String: Any]?) async throws(JoinedRouteRefused) -> (peer: String, socket: String) {
        guard let line = await line() else { throw JoinedRouteRefused(answer: .unavailable("acpmux")) }
        defer { line.close() }
        let routes = (await line.call("_acpmux/machine_routes", [:]))?["machines"] as? [[String: Any]] ?? []
        guard let route = pick(routes), let peer = route["daemonId"] as? String else {
            throw JoinedRouteRefused(answer: .unavailable("machine.unlisted"))
        }
        guard await line.call("_acpmux/machine_route_probe", ["daemonId": peer]) != nil else {
            throw JoinedRouteRefused(answer: JoinedDialAnswer(refusal: line.lastErrorReason, platform: platform))
        }
        guard let socket = route["socket"] as? String, socket.hasPrefix("/") else {
            throw JoinedRouteRefused(answer: .unavailable("route.socket"))
        }
        return (peer, socket)
    }
}

/// No way in to a joined Mac now, and why.
public nonisolated struct JoinedRouteRefused: Error, Equatable, Sendable {
    public let answer: JoinedDialAnswer
}

extension JoinedDialAnswer {
    /// The other Mac's person has not allowed this one: only a person's own Open asks again.
    public nonisolated var waitsForPerson: Bool { self == .consentRequired || self == .consentDeclined }

    /// Why the Mac named `name` is not connected, in the person's words; nil when it opened.
    public nonisolated func reason(name: String) -> String? { MachineFileOpenRefusal(answer: self, name: name)?.message }
}
