import Foundation
public import CmuxNextDaemon

nonisolated extension TerminalAttachMachine {
    // MARK: Transitions
    internal mutating func start() -> [Effect] {
        guard phase == .detached else { return [] }
        let pending = newPending(failures: 1)
        phase = .attaching(pending)
        return (untilLive.map { announce($0) } ?? []) + [.open(attempt: pending.attempt, size: pending.size)]
    }

    internal mutating func opened(_ link: Link, attempt: Int) -> [Effect] {
        guard var pending = pendingAttach, pending.attempt == attempt, pending.link == nil else {
            // Closed meanwhile, or a superseded attempt: free it now.
            return [.detach(link)]
        }
        pending.link = link
        setPending(pending)
        return []
    }

    internal mutating func openFailed(attempt: Int) -> [Effect] {
        guard let pending = pendingAttach, pending.attempt == attempt, pending.link == nil else { return [] }
        if exitAfterReplay {
            phase = .detached
            return processExited()
        }
        return disconnect(.attachFailed, after: pending)
    }

    /// The daemon has no such terminal: nothing to wait for or retry, and no terminal for the keys typed meanwhile.
    internal mutating func openRefused(attempt: Int) -> [Effect] {
        guard let pending = pendingAttach, pending.attempt == attempt, pending.link == nil else { return [] }
        if exitAfterReplay { phase = .detached; return processExited() }
        reattachRequested = false
        return end(as: .gone, detaching: nil) + announce(.disconnected(.terminalClosed, reconnecting: false))
    }

    /// The App says the terminal or the connection is back: a `gone` view asks once more, as a disconnected one does.
    internal mutating func reconnectByApp() -> [Effect] {
        if phase == .gone { phase = .disconnected(Disconnected(reason: .terminalClosed, failedReconnects: 0)) }
        return reconnect()
    }

    internal mutating func replayDelivered(_ link: Link) -> [Effect] {
        guard let pending = pendingAttach, pending.link == link else { return [] }
        if exitAfterReplay {
            phase = .live(link)
            return processExited()
        }
        phase = .live(link)
        wentLive = true
        // A replay completes this reconnect run. A later stream loss must get a fresh
        // automatic retry budget instead of inheriting transient failures from this one.
        autoReconnects = 0
        reattachRequested = false
        reportedSize = pending.size
        claimed = claimsOnAttach && visible && pending.size != nil && pending.size == announcedSize && pending.size == desiredSize
        var effects = announce(.connected)
        // Hidden while it attached (a background tab, a re-attach while parked): the size its attach
        // reported does not count toward the grid.
        if !visible {
            hiddenOn = link
            effects.append(.hide(link))
        }
        effects += syncGeometry(link)
        effects += queuedInput.map { .send(link, $0) }
        queuedInput = []
        queuedInputBytes = 0
        return effects
    }

    internal mutating func input(_ data: Data) -> [Effect] {
        guard !data.isEmpty else { return [] }
        switch phase {
        case .live(let link):
            // Geometry first, so the program sees this view's width before the key.
            return reclaim() + [.send(link, data)]
        case .closed, .exited, .gone:
            droppedInputBytes += data.count
            return []
        case .detached, .attaching, .reattaching, .disconnected:
            guard queuedInputBytes + data.count <= Self.maxQueuedInputBytes else {
                droppedInputBytes += data.count
                return []
            }
            queuedInput.append(data)
            queuedInputBytes += data.count
            // A key press in a disconnected view re-attaches; the keys go
            // after the replay.
            return reconnect()
        }
    }

    internal mutating func resize(_ size: CellSize) -> [Effect] {
        guard size.cols > 0, size.rows > 0 else { return [] }
        let changed = desiredSize != size
        desiredSize = size
        guard let link = liveLink, visible else { return [] }
        // A visible pane that resized takes geometry back, whoever held it.
        guard changed || !claimed || reportedSize != size else { return [] }
        return claim(link, size)
    }

    /// The stream announced `size`. Another client's grid means this view no longer holds
    /// geometry; its next key press or focus claims again. Its own earlier reports are not.
    internal mutating func gridAnnounced(_ link: Link, size: CellSize) -> [Effect] {
        // A pending attach's own grid is the daemon's grid too: its replay's claim of that size waits for no echo.
        if pendingAttach?.link == link { announcedSize = size; return [] }
        guard liveLink == link else { return [] }
        announcedSize = size
        if let mine = echoesDue.firstIndex(of: size) { echoesDue.removeFirst(mine + 1); return [] }
        guard claimed, size != reportedSize else { return [] }
        claimed = false; echoesDue = []
        return []
    }

    /// Focus or a click: a disconnected view re-attaches; a live one takes
    /// geometry back.
    internal mutating func focused() -> [Effect] {
        if liveLink == nil { return reconnect() }
        return reclaim()
    }

    /// Take over always sends: under `priority` a claim that did not win changes no grid, so
    /// `claimed` stays set and `reclaim` would send nothing on the next click.
    internal mutating func takeOver(setLatest: Bool) -> [Effect] {
        if liveLink == nil { return reconnect() }
        guard let link = liveLink, visible, let size = desiredSize else { return [] }
        // The bookkeeping of a claim (claimed, reported size, echo due); the effect also claims.
        _ = claim(link, size)
        return [.takeOver(link, size, setLatest: setLatest)]
    }

    /// Key press or focus: a visible view that lost geometry takes it back.
    internal mutating func reclaim() -> [Effect] {
        guard let link = liveLink, visible, !claimed, let size = desiredSize else { return [] }
        return claim(link, size)
    }

    internal mutating func setVisible(_ visible: Bool) -> [Effect] {
        guard self.visible != visible else { return [] }
        self.visible = visible
        // Shown again: a disconnected view re-attaches, one waiting out a backoff now.
        if visible, liveLink == nil { return reconnect() }
        guard let link = liveLink else { return [] }
        if !visible {
            // The claim stays: hidden, the view only stops counting toward the grid (no PTY resize,
            // no report or claim to show it again). Another client's grid meanwhile clears `claimed`.
            guard claimed || reportedSize != nil else { return [] }
            hiddenOn = link
            return [.hide(link)]
        }
        let unhide: [Effect] = hiddenOn == link ? [.unhide(link)] : []
        hiddenOn = nil
        return unhide + syncGeometry(link)
    }

    internal mutating func ended(_ link: Link, reason: TerminalChannelCloseReason) -> [Effect] {
        let current: Link?
        let failures: Int
        switch phase {
        case .live(let live):
            current = live
            failures = 0
        case .attaching(let pending), .reattaching(let pending):
            current = pending.link
            failures = pending.failures
        case .detached, .disconnected, .exited, .gone, .closed:
            return []
        }
        guard current == link else { return [] }
        guard reason == .overflow, failures < Self.maxAttempts else {
            let mapped: DisconnectReason = switch reason {
            case .overflow: .fellBehind
            case .connectionLost: .connectionLost
            case .surfaceGone, .detachedByClient: .streamEnded
            }
            if exitAfterReplay {
                phase = .detached
                return [.detach(link)] + processExited()
            }
            return [.detach(link)] + disconnect(mapped, after: pendingAttach)
        }
        // This view fell behind: drop the link and attach again for a fresh
        // replay. Input typed meanwhile queues until that replay.
        let pending = newPending(failures: failures + 1)
        phase = .reattaching(pending)
        claimed = false; reportedSize = nil; echoesDue = []; announcedSize = nil; hiddenOn = nil
        return [.detach(link), .open(attempt: pending.attempt, size: pending.size)]
    }

    /// Starts one re-attach of a disconnected view. Anything else (an attach
    /// already pending, a live, exited or closed view) ignores it.
    ///
    /// An event (a key, focus, shown again, Retry, the terminal or the
    /// connection back) opens at once and restarts its backoff;
    /// it also cuts short a self-started re-attach still waiting out its
    /// backoff (that attempt's late open is then detached as superseded).
    /// A self-started one waits the backoff for the larger of the failed
    /// re-attaches and the self-started ones before it, so a link that goes
    /// live and drops again and again still slows down to the capped wait.
    internal mutating func reconnect(byEvent: Bool = true) -> [Effect] {
        let reason: DisconnectReason
        let failed: Int
        switch phase {
        case .disconnected(let disconnected):
            reason = disconnected.reason
            failed = disconnected.failedReconnects
        case .reattaching(let pending) where byEvent && pending.link == nil && pending.waitsBackoff:
            reason = lastDisconnect
            failed = 0
        case .attaching, .reattaching:
            // An attach is in flight: the event must not be lost if it fails (`disconnect`).
            if byEvent { reattachRequested = true }
            return []
        default:
            return []
        }
        if byEvent { autoReconnects = 0 }
        reattachRequested = false
        let stillRestoring = untilLive == .restoring && !wentLive
        var wait = byEvent ? 0 : max(failed, autoReconnects - 1)
        if stillRestoring, autoReconnects <= Self.quietRestoreReconnects { wait = min(wait, Self.restoreBackoffCap) }
        lastAttempt += 1
        var pending = Pending(attempt: lastAttempt, failures: 1, size: visible ? (desiredSize ?? initialSize) : nil, link: nil,
                              reconnects: byEvent ? 0 : failed)
        pending.waitsBackoff = wait > 0
        phase = .reattaching(pending)
        lastDisconnect = reason
        let open: Effect = wait == 0
            ? .open(attempt: pending.attempt, size: pending.size)
            : .openAfterBackoff(attempt: pending.attempt, size: pending.size, failedReconnects: wait)
        let quiet = stillRestoring ? Self.quietRestoreReconnects : Self.quietReconnects
        let status: LinkStatus = if !byEvent, autoReconnects > quiet {
            .disconnected(reason, reconnecting: false)
        } else if let untilLive, !wentLive {
            untilLive
        } else {
            .disconnected(reason, reconnecting: true)
        }
        return announce(status) + [open]
    }

    /// The attach (or the stream) failed: keep the last screen and queued
    /// input. A visible view re-attaches by itself after the backoff, which
    /// caps at the App's maximum; a hidden one waits for an event. A failed
    /// re-attach counts toward the backoff of the next one.
    internal mutating func disconnect(_ reason: DisconnectReason, after pending: Pending?) -> [Effect] {
        let failed = pending?.reconnects.map { $0 + 1 } ?? 0
        phase = .disconnected(Disconnected(reason: reason, failedReconnects: failed))
        claimed = false; reportedSize = nil; echoesDue = []; announcedSize = nil; hiddenOn = nil
        // The connection came back (or a key or focus) while this attach was in flight.
        if reattachRequested { return reconnect() }
        if visible, reason != .fellBehind {
            autoReconnects += 1
            return reconnect(byEvent: false)
        }
        return announce(.disconnected(reason, reconnecting: false))
    }

    internal mutating func processExited() -> [Effect] {
        let link: Link?
        switch phase {
        case .exited, .gone, .closed: return []
        case .live(let live): link = live
        case .attaching, .reattaching:
            // Let the pending replay show the last screen first.
            exitAfterReplay = true
            return []
        case .detached, .disconnected: link = nil
        }
        return end(as: .exited, detaching: link) + announce(.exited)
    }

    /// The daemon reports the terminal running after it reported it dead.
    /// A pending exit is withdrawn; an exited view attaches again for a fresh
    /// replay. A live or disconnected view is unaffected (the App's
    /// `reconnect` covers a disconnected one).
    internal mutating func processRevived() -> [Effect] {
        switch phase {
        case .attaching, .reattaching:
            exitAfterReplay = false
            return []
        case .exited:
            exitAfterReplay = false
            phase = .disconnected(Disconnected(reason: .streamEnded, failedReconnects: 0))
            return reconnect()
        case .disconnected, .gone:
            return reconnectByApp()
        case .detached, .live, .closed:
            return []
        }
    }

    internal mutating func announce(_ status: LinkStatus) -> [Effect] {
        guard self.status != status else { return [] }
        self.status = status
        return [.status(status)]
    }

    internal mutating func close() -> [Effect] {
        switch phase {
        case .closed:
            return []
        case .detached, .disconnected, .exited, .gone:
            return terminate(detaching: nil)
        case .live(let link):
            return terminate(detaching: link)
        case .attaching(let pending), .reattaching(let pending):
            // An open still in flight is detached when it completes (`opened`).
            return terminate(detaching: pending.link)
        }
    }

    // MARK: Helpers

    internal var pendingAttach: Pending? {
        switch phase {
        case .attaching(let pending), .reattaching(let pending): pending
        default: nil
        }
    }

    internal mutating func newPending(failures: Int) -> Pending {
        lastAttempt += 1
        return Pending(attempt: lastAttempt, failures: failures, size: visible ? (desiredSize ?? initialSize) : nil, link: nil)
    }

    internal mutating func setPending(_ pending: Pending) {
        if case .reattaching = phase { phase = .reattaching(pending) } else { phase = .attaching(pending) }
    }

    /// Brings the live link's geometry in line with the desired size and
    /// visibility: a visible view reports its latest grid and claims.
    internal mutating func syncGeometry(_ link: Link) -> [Effect] {
        guard visible, let size = desiredSize, !claimed || reportedSize != size else { return [] }
        return claim(link, size)
    }

    internal mutating func claim(_ link: Link, _ size: CellSize) -> [Effect] {
        claimed = true
        reportedSize = size
        if size != announcedSize || !echoesDue.isEmpty { echoesDue = Array((echoesDue + [size]).suffix(8)) }
        return [.claim(link, size)]
    }

    internal mutating func terminate(detaching link: Link?) -> [Effect] { end(as: .closed, detaching: link) + [.finish] }

    /// The attachment is over as `ended` (exited, gone, closed): queued input is dropped and counted, `link` detached.
    internal mutating func end(as ended: Phase, detaching link: Link?) -> [Effect] {
        phase = ended
        droppedInputBytes += queuedInputBytes
        queuedInput = []
        queuedInputBytes = 0
        claimed = false; reportedSize = nil; echoesDue = []; announcedSize = nil; hiddenOn = nil
        return link.map { [Effect.detach($0)] } ?? []
    }
}
