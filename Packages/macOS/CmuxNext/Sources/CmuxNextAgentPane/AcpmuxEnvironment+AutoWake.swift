public import CmuxNextCompat
public import Foundation

/// Auto's wake notice (plans/cmux-next/auto-mode/DESIGN.md, "Laptop wake"): when macOS wakes, acpmux
/// checks the chats it ran before the sleep, and gives up the ones the Cloud took over meanwhile.
/// The app only says that the Mac woke; what follows is acpmux's.
nonisolated extension AcpmuxEnvironment {
    /// The request acpmux takes the wake as. No params.
    static let autoSessionWakeMethod = "_acpmux/auto_session/wake"

    /// Tells this daemon that macOS woke, and answers whether it took the notice. It never starts a
    /// daemon: with none running there is no chat to check. An acpmux that predates Auto answers
    /// "method not found", which is nothing to report either.
    @discardableResult
    public func autoSessionWake(deadline: Duration = .seconds(5)) async -> Bool {
        (try? await AcpmuxStatusClient.call(socketPath: socketPath, method: Self.autoSessionWakeMethod, deadline: deadline)) != nil
    }

    /// The request that moves an Auto chat now (acpmux `auto_session/surface.rs`).
    static let autoSessionMoveMethod = "_acpmux/auto_session/move"

    /// What ``autoSessionMove(session:toCloud:deadline:)`` got.
    public enum AutoSessionMove: Sendable, Equatable {
        /// The Cloud took the move; `machine` is the Cloud machine that holds the chat, when named.
        case moved(machine: String?)
        /// The chat has Auto off (`auto.off`), or this acpmux predates Auto: the session move is its move.
        case notAuto
        /// acpmux refused the move, in its words: nothing moved.
        case refused(String)
    }

    /// Moves Auto chat `session` to the Cloud (`toCloud`) or home, the way its place menu does. An Auto
    /// chat changes machine only through the Cloud store (RFD 0172): a session move of it is refused
    /// `transfer.auto`. Any failure to ask (no daemon, no answer) is ``AutoSessionMove/notAuto``, so the
    /// caller's own move runs as it did before Auto.
    public func autoSessionMove(session: String, toCloud: Bool, deadline: Duration = .seconds(60)) async -> AutoSessionMove {
        do {
            let answer = try await AcpmuxStatusClient.call(socketPath: socketPath, method: Self.autoSessionMoveMethod,
                                                           params: ["sessionId": session, "to": toCloud ? "cloud" : "local"],
                                                           deadline: deadline, detailed: true)
            return .moved(machine: (answer["autoSession"] as? [String: Any])?["machine"] as? String)
        } catch let error as AcpmuxRPCError {
            if error.isMethodMissing || error.isUnreachable || error.name == "auto.off" { return .notAuto }
            return .refused(error.message)
        } catch {
            return .notAuto
        }
    }

    /// Move to Cloud of an Auto chat, for the app's Move to Cloud (CloudMove.swift), off the caller's actor: the
    /// Cloud store moves it through the acpmux this app runs. nil: the chat is not Auto (or no acpmux), so the
    /// caller's session move runs. A refusal throws ``AutoSessionMoveRefused`` in acpmux's words: nothing moved.
    @concurrent public static func moveAutoChatToCloud(session: String, build: BuildIdentity?) async throws -> AutoSessionMoved? {
        guard let acpmux = await resolvedApp(build: build, mock: false) else { return nil }
        switch await acpmux.autoSessionMove(session: session, toCloud: true) {
        case .notAuto: return nil
        case .refused(let message): throw AutoSessionMoveRefused(message: message)
        case .moved(let machine): return AutoSessionMoved(machine: machine)
        }
    }

    /// The wake notice for the acpmux this app runs (``resolvedApp(build:mock:)``), off the caller's
    /// actor.
    @concurrent public static func relaySystemWake(build: BuildIdentity?) async {
        await resolvedApp(build: build, mock: false)?.autoSessionWake()
    }

    /// The wake notice, sent while the caller's own wake work runs, so neither waits for the other.
    /// The caller's task owns both and this returns when both ended: the Cloud service's wake
    /// observer (CloudService.swift).
    public static func relaySystemWake(build: BuildIdentity?, alongside work: () async -> Void) async {
        async let told: Void = relaySystemWake(build: build)
        await work()
        await told
    }
}

/// An Auto chat the Cloud store moved (``AcpmuxEnvironment/moveAutoChatToCloud(session:build:)``): it stays
/// in its tab, wherever it runs. `machine`: the Cloud machine that holds it, when acpmux names one.
public struct AutoSessionMoved: Sendable, Equatable {
    public let machine: String?
}

/// acpmux refused an Auto chat's move, in its words (`message`): nothing moved.
public struct AutoSessionMoveRefused: Error, LocalizedError, Sendable, Equatable {
    public let message: String
    public var errorDescription: String? { message }
}
