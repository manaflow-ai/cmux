import Foundation

/// Which chats attach first on a connection (cmux#74478: a chat took 30 s or more to open).
///
/// The phone keeps a source for every chat it opened in this launch (a workspace's agent tabs, Home
/// and Feed cards, chats opened before), and each one attached the moment the channel was ready:
/// on Austin's iPhone two dozen attaches of up to 128 KB each went out together after every
/// reconnect, beside the chat list's pages. The chat the person was looking at waited behind all of
/// them on the one channel (and on a Mac at full load, behind its CPU), and its spinner said
/// "Connecting to <Mac>…" or "Loading chat…" meanwhile.
///
/// Now a chat a transcript shows (`AgentChatStore.isShown`, through
/// ``AgentSessionSource/shownChanged(_:)``) attaches at once. Every other chat waits its turn: at
/// most ``backgroundLimit`` at a time, none while a shown chat attaches, and a waiting chat that
/// comes on screen goes at once.
@MainActor
final class AcpmuxAttachLane {
    /// Chats not on screen that attach at the same time.
    static let backgroundLimit = 2

    struct Ticket: Hashable {
        fileprivate let id: UUID
        let foreground: Bool
    }

    private struct Waiter {
        let id: UUID
        let isShown: @MainActor () -> Bool
        let continuation: CheckedContinuation<Ticket?, Never>
    }

    private var foreground: Set<UUID> = []
    private var background: Set<UUID> = []
    private var waiting: [Waiter] = []

    /// Attaches running now, shown and not (tests).
    var running: (foreground: Int, background: Int) { (foreground.count, background.count) }
    /// Chats waiting for their turn (tests).
    var waitingCount: Int { waiting.count }

    /// Waits for this chat's turn; nil when the waiting task was cancelled (it attaches nothing).
    /// `isShown` is read again whenever the lane moves, so a chat that came on screen while it
    /// waited goes at once. Every ticket is handed back with ``leave(_:)``.
    func enter(isShown: @escaping @MainActor () -> Bool) async -> Ticket? {
        if Task.isCancelled { return nil }
        if let ticket = admit(shown: isShown()) { return ticket }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                waiting.append(Waiter(id: id, isShown: isShown, continuation: continuation))
                // Cancelled before it was queued: the handler below found nothing to take out.
                if Task.isCancelled { take(id)?.continuation.resume(returning: nil) }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.take(id)?.continuation.resume(returning: nil) }
        }
    }

    /// The attach ended (caught up, failed or was cancelled): the next chats go.
    func leave(_ ticket: Ticket) {
        if ticket.foreground { foreground.remove(ticket.id) } else { background.remove(ticket.id) }
        advance()
        if foreground.isEmpty {
            let idle = foregroundIdle
            foregroundIdle = []
            for continuation in idle { continuation.resume() }
        }
    }

    private var foregroundIdle: [CheckedContinuation<Void, Never>] = []

    /// Returns once no chat on screen is attaching, at most `bound` later: the chat list's later
    /// pages (each up to hundreds of rows) wait for the chat the person opened, rather than going
    /// ahead of it on the channel.
    func untilShownAttached(bound: Duration = .seconds(10)) async {
        guard !foreground.isEmpty, !Task.isCancelled else { return }
        let timer = Task { @MainActor [weak self] in
            try? await Task.sleep(for: bound)
            guard let self else { return }
            let idle = self.foregroundIdle
            self.foregroundIdle = []
            for continuation in idle { continuation.resume() }
        }
        defer { timer.cancel() }
        await withCheckedContinuation { continuation in
            foregroundIdle.append(continuation)
        }
    }

    /// A chat came on screen or went away: what waits is judged again.
    func shownChanged() { advance() }

    private func admit(shown: Bool) -> Ticket? {
        let id = UUID()
        if shown {
            foreground.insert(id)
            return Ticket(id: id, foreground: true)
        }
        guard foreground.isEmpty, background.count < Self.backgroundLimit else { return nil }
        background.insert(id)
        return Ticket(id: id, foreground: false)
    }

    private func advance() {
        // Shown chats first, whatever their place in the line.
        for waiter in waiting where waiter.isShown() {
            _ = take(waiter.id)
            waiter.continuation.resume(returning: admit(shown: true))
        }
        while let next = waiting.first, let ticket = admit(shown: false) {
            waiting.removeFirst()
            next.continuation.resume(returning: ticket)
        }
    }

    private func take(_ id: UUID) -> Waiter? {
        guard let index = waiting.firstIndex(where: { $0.id == id }) else { return nil }
        return waiting.remove(at: index)
    }
}
