/// Tracks early prerendered `#nt-boot` reveal independently from full hydrated `AgentPaneModel.hasPainted`
/// so cold New Tab opens reveal immediately while parked spare covers still wait for hydrated `NewTabScreen`.
@MainActor
struct AgentPaneBootPaint {
    private(set) var painted = false
    private var waiters: [() -> Void] = []

    mutating func whenPainted(_ body: @escaping () -> Void) {
        if painted { body() } else { waiters.append(body) }
    }

    mutating func mark() {
        guard !painted else { return }
        painted = true
        let pending = waiters
        waiters = []
        for waiter in pending { waiter() }
    }

    mutating func reset() {
        painted = false
        waiters = []
    }
}

extension AgentPaneModel {
    /// Whether the prerendered New Tab boot frame has painted. A page that became a chat has none to show:
    /// its earlier boot frame is the New Tab composer, which must not stand in for the loading transcript.
    public var hasBootPainted: Bool { newTab != nil && bootPaint.painted }
    /// Runs `body` once the page has drawn its first frame: now if it has.
    public func whenPainted(_ body: @escaping () -> Void) { if hasPainted { body() } else { paintWaiters.append(body) } }
    /// Runs `body` once the prerendered New Tab boot frame or the full page has painted: now if either has.
    /// A chat's page waits for its own paint (``hasBootPainted``).
    public func whenBootOrPainted(_ body: @escaping () -> Void) {
        if hasPainted { body() } else if newTab == nil { whenPainted(body) } else { bootPaint.whenPainted(body) }
    }

    /// Runs `body` once the page's handshake has completed: now if it has. Chains onto any prior waiter.
    public func whenHandshaked(_ body: @escaping () -> Void) {
        if hasHandshake { body(); return }
        let previous = onHandshake
        onHandshake = { [weak self] in self?.onHandshake = nil; previous?(); body() }
    }

    func markPainted() {
        guard !hasPainted else { return }
        hasPainted = true
        bootPaint.mark()
        openWaits.paint(chat: sessionId != nil, fromKeptTail: paintedFromKeptTail)
        let waiters = paintWaiters; paintWaiters = []
        for waiter in waiters { waiter() }
    }
}

extension AgentPaneView {
    /// Whether this page shows drawn and takes keys: it is in a window and not hidden, it drew its first frame
    /// (``AgentPaneModel/hasPainted``, so its loading state left) and its handshake ran. The instant-create bench's
    /// `ready_ms` for Cmd-N and Cmd-T.
    public var isShownReady: Bool { window != nil && !isHidden && model.hasPainted && model.hasHandshake }
}
