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

extension TerminalAttachment {
    /// Whether an attach leaves a tab whose shell waits to start as it is (`attach-no-start-v1`).
    public enum StartsNothing: Sendable {
        case no
        /// Where the daemon can; an older one starts the shell.
        case whereItCan
        /// Or else no attach: ``ParkedTerminal``.
        case orFails

        func request(_ request: AttachSurfaceRequest, _ identity: IdentifyRequest.Response) throws -> AttachSurfaceRequest {
            guard self != .no else { return request }
            var request = request
            if identity.supports(DaemonCapability.attachNoStart.rawValue) {
                request.start = false
            } else if self == .orFails {
                throw ParkedTerminal(screen: nil)
            }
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
    /// Refuses an attach of a machine's `viewer` to a parked `terminal` of `store`: an older cmux there starts its shell.
    @MainActor public static func refuse(_ terminal: ResourceID?, in store: DaemonStore, viewer: Bool) throws {
        if viewer, let terminal, store.tab(terminalResource: terminal)?.isParked == true { throw ParkedTerminal(screen: nil) }
    }

    /// Returns when tab `key` of `store` is not parked, or not there, or the caller's task ends.
    @MainActor public static func waitWhileParked(_ key: String, in store: DaemonStore) async {
        for await waits in ObservationStream({ [weak store] in store?.tab(idOrResource: key)?.isParked ?? false }) where !waits { return }
    }
}
