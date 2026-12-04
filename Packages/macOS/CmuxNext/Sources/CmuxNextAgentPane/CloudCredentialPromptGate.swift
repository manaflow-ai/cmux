import Foundation

/// Coordinates a Cloud chat's background credential restore with its prompts.
///
/// The restore starts opportunistically beside the handshake without waking a paused or disconnected
/// machine, so opening a Cloud chat never blocks on a round trip to the VM (nor wakes a paused one).
/// Before a prompt goes out (`session/prompt`), ``waitBeforePrompt()`` awaits that restore — and
/// retries once with reconnect allowed if the open-time check could not reach the machine — bounded
/// by ``bounded(_:limit:)`` even when the awaited work ignores task cancellation.
public actor CloudCredentialPromptGate {
    /// Longest a prompt waits on the credential restore before going out anyway.
    public nonisolated static let defaultLimit: Duration = .seconds(15)

    /// Restores the chat's model credential; returns true when the machine answered (even if no
    /// credential needed delivery), false when the machine could not be reached.
    public typealias Restore = @Sendable (_ allowReconnect: Bool) async -> Bool

    private let restore: Restore
    private var initial: Task<Bool, Never>?
    private var retry: Task<Bool, Never>?
    private var restored = false

    public init(restore: @escaping Restore) {
        self.restore = restore
        // task-owner: one opportunistic restore per handshake, beside it (never wakes a paused machine); prompts await it
        initial = Task { await restore(false) }
    }

    /// Waits for the opportunistic restore; if it did not reach the machine, retries once with reconnect allowed.
    public func waitBeforePrompt() async {
        if restored { return }
        if let initial {
            let reached = await initial.value
            self.initial = nil
            if reached {
                restored = true
                return
            }
        }
        if restored { return }
        let task: Task<Bool, Never>
        if let existing = retry {
            task = existing
        } else {
            let restore = self.restore
            // task-owner: one reconnect-capable restore before the first prompt after an offline/paused open
            let started = Task { await restore(true) }
            retry = started
            task = started
        }
        let reached = await task.value
        if retry == task { retry = nil }
        if reached { restored = true }
    }

    /// Waits for `gate`, at most `limit`, even when `gate` ignores task cancellation (such as awaiting a shared `Task`).
    public nonisolated static func bounded(_ gate: @escaping @Sendable () async -> Void,
                                         limit: Duration = defaultLimit) async {
        let signal = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        // task-owner: waits for `gate` without holding the caller past `limit`; ends when `gate` ends.
        let work = Task {
            await gate()
            signal.continuation.finish()
        }
        // task-owner: one-shot deadline for `bounded`; cancelled as soon as `gate` finishes or caller cancels.
        let deadline = Task {
            // wakeup-allow: one-shot deadline so a stuck credential restore never holds a prompt past defaultLimit
            try? await Task.sleep(for: limit)
            signal.continuation.finish()
        }
        await withTaskCancellationHandler {
            for await _ in signal.stream {}
        } onCancel: {
            work.cancel()
            deadline.cancel()
            signal.continuation.finish()
        }
        deadline.cancel()
    }
}

/// Capabilities advertised by ``RemoteAcpmuxWire`` in `initialize`, either already known from the
/// live daemon's `Identify` or probed concurrently from the remote client on first connect.
nonisolated struct RemoteWireCapabilities: Sendable {
    let login: Bool
    let side: Bool
    let fork: Bool
    let known: Bool

    static func resolve(known: RemoteWireCapabilities, machineSignIn: Bool,
                        ownerCloud: (@Sendable () async -> Bool)?,
                        client: (any AgentSessionRemoteClient)?) async -> (owned: Bool, login: Bool, side: Bool, fork: Bool) {
        async let owned = probeOwner(ownerCloud)
        if !known.known, let client {
            async let login = probeLogin(client, allowed: machineSignIn)
            async let side = client.servesSide()
            async let fork = client.servesFork()
            return await (owned, login, side, fork)
        }
        return (await owned, known.login && machineSignIn, known.side, known.fork)
    }

    private static func probeOwner(_ ownerCloud: (@Sendable () async -> Bool)?) async -> Bool {
        await ownerCloud?() ?? false
    }

    private static func probeLogin(_ client: any AgentSessionRemoteClient, allowed: Bool) async -> Bool {
        allowed ? await client.servesLogin() : false
    }
}
