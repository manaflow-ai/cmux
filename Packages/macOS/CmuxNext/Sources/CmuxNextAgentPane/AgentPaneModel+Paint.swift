/// Tracks early prerendered `#nt-boot` reveal independently from full hydrated `AgentPaneModel.hasPainted`
/// so cold New Tab opens reveal immediately while parked spare covers still wait for hydrated `NewTabScreen`.
///
/// The boot frame is an empty composer box: no chips, no controls, no trust card. It is the right first frame over an
/// empty pane, and the wrong one over a complete picture of the page (the kept New Tab picture a Cmd-T draws, a
/// relaunch's last frame): there the pane read complete picture, empty box, complete page (Aziz 2026-12-07). So a
/// picture that stands under the page before its boot frame showed covers it (``cover(_:)``): the boot paint is still
/// recorded (``painted``) and still ends the waits that only ask whether the page drew (``whenPainted(_:)``, a pane's
/// paint hold), but the waits that put the page on screen (``whenShown(_:)``: the loading state's end, the hold that
/// keeps a Chromium page outside the window, the clearing of the picture) run at the page's own paint, or when the
/// picture goes first.
///
/// A class, not a struct: its waits run with no access to the model's storage held. One of them can end a pane's hold,
/// whose layout clears the picture, which comes back here (``AgentPaneView/pictureBelowWent()``), and others read
/// ``painted``; inside a mutating call on the model's stored struct each of those is an overlapping access.
@MainActor
final class AgentPaneBootPaint {
    private(set) var painted = false
    var contentPaintRevision = 0
    var awaitingChatPaint = false
    /// A complete picture stands under the page and its boot frame has not shown: that frame is not put over it.
    private(set) var covered = false
    private var waiters: [(shown: Bool, body: () -> Void)] = []

    /// Whether the boot frame is what the pane shows: it painted with no picture standing in its place.
    var shows: Bool { painted && !covered }

    func whenPainted(_ body: @escaping () -> Void) {
        if painted { body() } else { waiters.append((shown: false, body: body)) }
    }

    /// Runs `body` once the boot frame shows (``shows``), or at ``markWhole()``: now if it shows.
    func whenShown(_ body: @escaping () -> Void) {
        if shows { body() } else { waiters.append((shown: true, body: body)) }
    }

    func mark() {
        guard !painted else { return }
        painted = true
        run(shown: !covered)
    }

    /// The page's own app painted: every wait ends, under a picture too.
    func markWhole() {
        painted = true
        run(shown: true)
    }

    /// A picture came to stand under the page (`covers`), or went. A boot frame that shows already stays shown: a
    /// picture that comes after it covers nothing. One that painted under the picture shows as the picture goes.
    func cover(_ covers: Bool) {
        if covers {
            if !painted { covered = true }
        } else if covered {
            covered = false
            if painted { run(shown: true) }
        }
    }

    /// The page starts over (a spare taken for a chat). Whether a picture stands under it is the view's to say.
    func reset() {
        painted = false
    }

    /// Runs the waits in the order they were asked, as one list did: all of them, or (`shown` false, the boot frame
    /// painted under a picture) only those that do not put the page on screen.
    private func run(shown: Bool) {
        var due: [() -> Void] = []
        var kept: [(shown: Bool, body: () -> Void)] = []
        for waiter in waiters {
            if shown || !waiter.shown { due.append(waiter.body) } else { kept.append(waiter) }
        }
        waiters = kept
        for body in due { body() }
    }
}

extension AgentPaneModel {
    /// Whether the prerendered New Tab boot frame has painted.
    public var hasBootPainted: Bool { bootPaint.painted }
    /// Bumps on each content paint and New Tab <-> chat transition so hover-card captures refresh once the transcript renders.
    var contentPaintRevision: Int {
        get { bootPaint.contentPaintRevision }
        set { bootPaint.contentPaintRevision = newValue }
    }
    /// True after transitioning from a New Tab or another session until the new chat reports its own paint.
    var awaitingChatPaint: Bool {
        get { bootPaint.awaitingChatPaint }
        set { bootPaint.awaitingChatPaint = newValue }
    }
    /// Runs `body` once the page has drawn its first frame: now if it has.
    public func whenPainted(_ body: @escaping () -> Void) { if hasPainted { body() } else { paintWaiters.append(body) } }
    /// Runs `body` once the prerendered New Tab boot frame or the full page has painted: now if either has.
    public func whenBootOrPainted(_ body: @escaping () -> Void) { if hasPainted { body() } else { bootPaint.whenPainted(body) } }
    /// Runs `body` once the page may show on screen: the full page painted, or the New Tab boot frame did with no
    /// complete picture standing in its place (``pictureCovers(_:)``); now if either holds. Under such a picture the
    /// boot paint ends nothing here; the picture going first does.
    func whenBootShowsOrPainted(_ body: @escaping () -> Void) { if hasPainted { body() } else { bootPaint.whenShown(body) } }
    /// A complete picture of the page came to stand under it (``AgentPaneView/standOverPicture()``), or went
    /// (``AgentPaneView/pictureBelowWent()``): see ``AgentPaneBootPaint``.
    func pictureCovers(_ covers: Bool) { bootPaint.cover(covers) }

    /// Runs `body` once the page's handshake has completed: now if it has. Chains onto any prior waiter.
    public func whenHandshaked(_ body: @escaping () -> Void) {
        if hasHandshake { body(); return }
        let previous = onHandshake
        onHandshake = { [weak self] in self?.onHandshake = nil; previous?(); body() }
    }

    /// Records a paint report so hover-card captures refresh once the chat transcript settles or renders live.
    func noteContentPainted(settled: Bool) {
        if settled, newTab == nil { paintedSettled = true }
        if newTab == nil { awaitingChatPaint = false }
        contentPaintRevision += 1
    }

    /// Marks an in-place transition into a chat so hover-card captures wait for the chat's own paint.
    func noteChatTransition() {
        awaitingChatPaint = true
        contentPaintRevision += 1
    }

    func markPainted() {
        guard !hasPainted else { return }
        hasPainted = true
        if newTab == nil { awaitingChatPaint = false }
        contentPaintRevision += 1
        bootPaint.markWhole()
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
