import CmuxNextCompat
import Foundation

/// A terminal whose shell waits to start (`relaunch.on_show`), answered to an attach that must start nothing.
public struct ParkedTerminal: Error, Sendable, Equatable {
    /// The rows of its last screen; nil: that machine has none.
    public var screen: String?

    public init(screen: String?) { self.screen = screen }

    /// The saved screen of `target` on a machine that shows one without starting its shell. Nil from an older
    /// daemon, which gets no request, and when there is none or the terminal runs again.
    public static func savedScreen(of target: TerminalAttachment.Target, at endpoint: DaemonEndpoint) async -> String? {
        do {
            let attachment = try await TerminalAttachment.attach(endpoint: endpoint, target: target, size: nil, claimGeometry: false,
                                                                 clientName: "cmux-next-saved-screen", startsNothing: .orFails)
            attachment.detachNow()
        } catch {
            return (error as? ParkedTerminal)?.screen
        }
        return nil
    }
}

extension ParkedTerminal {
    /// The rows a card shows of terminal `tab` of `store`, read over `connection`, which starts nothing: its screen, or the
    /// saved one while its shell waits to start (`read-screen` starts it). Nil: not known now.
    @MainActor public static func screenText(of tab: TabModel, in store: DaemonStore, over connection: DaemonConnection?,
                                             at endpoint: () async throws -> DaemonEndpoint) async -> String? {
        guard store.hasLiveTree, let connection else { return nil }
        guard tab.isParked else { return try? await connection.request(ReadScreenRequest(surface: tab.surface), timeout: .seconds(2)).text }
        let target = TerminalAttachment.Target(surface: tab.surface, terminalResourceID: tab.terminalResourceID, generation: store.generation)
        guard store.identity?.supports(DaemonCapability.attachNoStart.rawValue) == true, let endpoint = try? await endpoint() else { return nil }
        return await savedScreen(of: target, at: endpoint)
    }
}

extension TerminalAttachment {
    /// Whether an attach leaves a tab whose shell waits to start as it is (`attach-no-start-v1`).
    public enum StartsNothing: Sendable {
        case no
        /// Where the daemon can. An older one starts the shell of a parked terminal, so it is asked only in its run `checked`,
        /// whose tree shows the terminal running (``ParkedTerminal/checked(_:_:in:viewer:)``).
        case whereItCan(checked: DaemonGeneration?)
        /// Or else no attach: ``ParkedTerminal``.
        case orFails

        func request(_ request: AttachSurfaceRequest, _ identity: IdentifyRequest.Response) throws -> AttachSurfaceRequest {
            if case .no = self { return request }
            var request = request
            if identity.supports(DaemonCapability.attachNoStart.rawValue) {
                request.start = false
                return request
            }
            guard case .whereItCan(let checked) = self, checked == identity.generation else { throw ParkedTerminal(screen: nil) }
            return request
        }
    }
}

extension AttachSurfaceRequest.Response {
    func notParked() throws -> Self {
        if parked == true { throw ParkedTerminal(screen: screen) }
        return self
    }
}

extension TabModel {
    /// Its shell waits to start until somebody needs it (`relaunch.on_show`).
    public var isParked: Bool { kind == .pty && dead && relaunch?.onShow == true }
}

extension ParkedTerminal {
    /// What a view attaches to.
    public enum Sought: Sendable {
        /// The terminal of the tab with this durable id.
        case tab(String)
        /// A terminal by its own id: it may have no tab on its machine, and then none there can wait to start.
        case terminal(ResourceID)
    }

    /// Refuses an attach of a machine's `viewer` unless `store` shows that the terminal runs: an older cmux there starts the
    /// shell of a parked one. The tree from before a reconnect shows nothing, nor does one without the tab.
    @MainActor public static func refuse(_ sought: Sought, in store: DaemonStore, viewer: Bool) throws {
        guard viewer else { return }
        let starts = switch sought {
        case .tab(let id): store.tab(idOrResource: id)?.isParked ?? true
        case .terminal(let id): store.tab(terminalResource: id)?.isParked ?? false
        }
        if starts || !store.hasLiveTree { throw ParkedTerminal(screen: nil) }
    }

    /// `endpoint` for a view of `sought`, with the daemon run whose tree lets the view attach (``refuse(_:in:viewer:)``).
    @MainActor public static func checked(_ endpoint: DaemonEndpoint, _ sought: Sought, in store: DaemonStore, viewer: Bool) throws -> DaemonEndpoint {
        try refuse(sought, in: store, viewer: viewer)
        var endpoint = endpoint
        if viewer { endpoint.generation = store.generation }
        return endpoint
    }

    /// Returns when tab `key` of `store` is not parked, or not there, or the caller's task ends.
    @MainActor public static func waitWhileParked(_ key: String, in store: DaemonStore) async {
        for await waits in ObservationStream({ [weak store] in store?.tab(idOrResource: key)?.isParked ?? false }) where !waits { return }
    }
}
