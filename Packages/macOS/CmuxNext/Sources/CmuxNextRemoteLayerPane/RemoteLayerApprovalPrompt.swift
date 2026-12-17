public import AppKit
import CmuxNextDesign
import CmuxNextWakeups
import os

/// Who asked to add a helper, as the approval card names them.
public nonisolated enum RemoteLayerApprovalRequester: Equatable, Sendable {
    /// The person, in a pane: Choose Helper, Add, Start.
    case person
    /// A program the kernel shows was started inside a cmux terminal (an agent), by its name.
    case insideCmux(String)
    /// A command at a cmux terminal's shell: no program but shells and cmux between it and cmux.
    case cmuxTerminal
    /// A program started outside cmux, by its name.
    case outsideCmux(String)
}

/// The person's answer to the approval card.
public nonisolated enum RemoteLayerApprovalAnswer: String, Sendable {
    case added
    case declined
    /// Declined less than ``RemoteLayerApprovalPrompt/declineMemory`` ago: refused without asking again.
    case declinedRecently = "declined_recently"
    case timedOut = "timed_out"
    /// The asker went away before the person answered (its tab closed, its request ended): the card goes, nothing is
    /// shown or added, and nothing is remembered as a decline.
    case withdrawn

    /// The refusal's code for a caller: a repeat of a decline is a decline.
    public var code: String { self == .declinedRecently ? Self.declined.rawValue : rawValue }
}

/// One question for the approval card: add this code, show this changed code of a helper already added, or show a
/// helper already added whose code is not sealed this one time.
public nonisolated struct RemoteLayerApprovalRequest: Equatable, Sendable {
    public var signer: RemoteLayerHelperSigner
    public var name: String
    /// A helper the person added, in other code.
    public var changed: Bool
    /// A helper the person added, whose code is not sealed (``RemoteLayerCode/sealed``): the answer holds for one start
    /// and adds nothing.
    public var once: Bool
    public var requester: RemoteLayerApprovalRequester
    /// The app's icon as PNG, nil for a bare executable.
    public var icon: Data?

    public init(signer: RemoteLayerHelperSigner, name: String, changed: Bool, once: Bool = false, requester: RemoteLayerApprovalRequester,
                icon: Data?) {
        self.signer = signer
        self.name = name
        self.changed = changed
        self.once = once
        self.requester = requester
        self.icon = icon
    }
}

/// cmux's approval card for helpers: the only way code becomes a helper cmux shows (PROTOCOL.md, "Which helpers cmux
/// shows"). It comes in at the top right of the window, under its title bar, as a notification does, and belongs to
/// that window: it never shows over other apps and never takes the keyboard from the person.
///
/// SECURITY: Add answers only the person's own click on it (``CmuxDialogPersonClick``: no key, no Accessibility press,
/// no click another process posts, none begun right after the card showed), and the card is left out of every capture
/// and screen share, so no agent sees the button it would aim at. Not Now takes any press. One question shows at a time,
/// in the order asked; questions about the same code wait on one card. A program asking again about code the person
/// declined within ``declineMemory`` is answered no without a card, so asking cannot wear the person down; a command the
/// person types at a cmux terminal's prompt is asked about once more (``remembersDecline(_:)``). A question no
/// one answers ends after ``lifetime``, and one whose asker went away (its tab closed, its request ended) leaves with it
/// (``withdraw(owner:)``): no card outlives what asked for it.
@MainActor
public final class RemoteLayerApprovalPrompt {
    /// The window the card shows in (the app's active main window).
    public var anchor: @MainActor () -> NSWindow? = { nil }
    /// SECURITY: whether an event is the person's own input (the app's strict source check); with none set, none is,
    /// and no click adds.
    public var isPersonEvent: @MainActor (NSEvent) -> Bool = { _ in false }
    /// How long a question waits for an answer.
    var lifetime: Duration = RemoteLayerControlMethods.personWait - .seconds(20)
    /// How long a decline answers a program's repeat of the same question.
    var declineMemory: Duration = .seconds(120)

    /// One asker waiting on a card: `owner` is the tab that asked (a pane's Add or Show Once), nil for a request.
    private struct Waiter {
        let id: Int
        let owner: String?
        let answer: CheckedContinuation<RemoteLayerApprovalAnswer, Never>
    }

    private struct Pending {
        let id: Int
        let request: RemoteLayerApprovalRequest
        var waiters: [Waiter]
    }

    private var queue: [Pending] = []
    private var nextID = 0
    /// When the person last declined each code (by its build): on any card, and on a card a command at a cmux
    /// terminal's prompt raised.
    private var declined: [String: ContinuousClock.Instant] = [:]
    private var declinedAtPrompt: [String: ContinuousClock.Instant] = [:]
    private var panel: CmuxFloatingDialogPanel?
    private let click = CmuxDialogPersonClick(activationDelay: { NSEvent.doubleClickInterval })
    private let expiry = DemandTimer(owner: "remote-layer.approval-expiry")

    private static let log = Logger(subsystem: "com.cmuxterm.app.next", category: "remote-layer-approval")

    static let addID = "add"
    static let notNowID = "notNow"
    public static let identifier = "remoteLayer.approval"

    /// Shows the card for a question, or takes it away (nil); tests replace it.
    var present: @MainActor (RemoteLayerApprovalRequest?) -> Void = { _ in }

    public init() {
        click.isPersonEvent = { [weak self] in self?.isPersonEvent($0) ?? false }
        present = { [weak self] request in self?.draw(request) }
    }

    /// The question on screen now (tests, the debug socket).
    public var shown: RemoteLayerApprovalRequest? { queue.first?.request }

    /// Asks the person about `request`; their answer, or ``RemoteLayerApprovalAnswer/timedOut``. `owner`: the tab whose
    /// pane asked, which takes its question back when it closes (``withdraw(owner:)``). A cancelled task's question is
    /// taken back too: the request it served ended.
    public func ask(_ request: RemoteLayerApprovalRequest, owner: String? = nil) async -> RemoteLayerApprovalAnswer {
        if remembersDecline(request) { return .declinedRecently }
        nextID += 1
        let waiterID = nextID
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (answer: CheckedContinuation<RemoteLayerApprovalAnswer, Never>) in
                if Task.isCancelled { return answer.resume(returning: .withdrawn) }
                let waiter = Waiter(id: waiterID, owner: owner, answer: answer)
                // The same question from the same asker waits for the same answer. A word for one start is never shared,
                // and one asker's card never answers another's: an answer starts only what the card said asked
                // (review of #79207: a program's opens joined the person's Show Once card, and its one click opened them all).
                if !request.once, let index = queue.firstIndex(where: {
                    !$0.request.once && $0.request.signer == request.signer && $0.request.changed == request.changed
                        && $0.request.requester == request.requester
                }) {
                    queue[index].waiters.append(waiter)
                    return
                }
                nextID += 1
                queue.append(Pending(id: nextID, request: request, waiters: [waiter]))
                if queue.count == 1 { showFirst() }
            }
        } onCancel: {
            // Cancelled from any thread; the questions are the main actor's. On its next turn, so a cancel made inside
            // one of the card's own callbacks never changes the line under it.
            MainDelivery().later { [weak self] in self?.withdraw { $0.id == waiterID } }
        }
    }

    /// Whether `request` repeats a question the person declined less than ``declineMemory`` ago, and so gets no card.
    /// The person's own press in a pane always asks. A command at a cmux terminal's prompt (the kernel shows nothing
    /// but shells and cmux between it and cmux: the person typed it) is refused only after a card such a command raised
    /// was declined, so a decline of an agent's question never stops the person's own open, and a loop at a prompt
    /// still gets one card, not one per turn. Any other program is refused after any decline.
    func remembersDecline(_ request: RemoteLayerApprovalRequest) -> Bool {
        guard request.requester != .person else { return false }
        let memory = request.requester == .cmuxTerminal ? declinedAtPrompt : declined
        guard let at = memory[request.signer.cdhash] else { return false }
        return ContinuousClock.now - at < declineMemory
    }

    /// The person's answer to the question shown, or the timeout's; then the next question.
    func answer(_ answer: RemoteLayerApprovalAnswer, id: Int? = nil) {
        guard let first = queue.first, id == nil || id == first.id else { return }
        queue.removeFirst()
        expiry.cancel()
        if answer == .declined {
            declined[first.request.signer.cdhash] = .now
            if first.request.requester == .cmuxTerminal { declinedAtPrompt[first.request.signer.cdhash] = .now }
        }
        first.waiters.forEach { $0.answer.resume(returning: answer) }
        showFirst()
    }

    /// Tab `owner` closed: the questions its pane asked are taken back, answered ``RemoteLayerApprovalAnswer/withdrawn``
    /// (not approved, and no decline is remembered), and a card no one waits on any more goes.
    public func withdraw(owner: String) {
        withdraw { $0.owner == owner }
    }

    /// Takes back each waiter `leaves` names. A question with waiters left stays for them.
    private func withdraw(_ leaves: (Waiter) -> Bool) {
        let shown = queue.first?.id
        var gone: [Waiter] = []
        for index in queue.indices {
            gone += queue[index].waiters.filter(leaves)
            queue[index].waiters.removeAll(where: leaves)
        }
        guard !gone.isEmpty else { return }
        queue.removeAll { $0.waiters.isEmpty }
        if queue.first?.id != shown {
            expiry.cancel()
            showFirst()
        }
        gone.forEach { $0.answer.resume(returning: .withdrawn) }
    }

    private func showFirst() {
        present(queue.first?.request)
        guard let first = queue.first else { return }
        let id = first.id
        expiry.schedule(after: lifetime) { @MainActor [weak self] in self?.answer(.timedOut, id: id) }
    }

    /// The card for `request`, or none.
    private func draw(_ request: RemoteLayerApprovalRequest?) {
        guard let request else {
            panel?.onHide = nil
            panel?.hide()
            panel = nil
            return
        }
        let panel = self.panel ?? makePanel()
        self.panel = panel
        panel.show(Self.spec(request)) { [weak self] id in
            // SECURITY: Add's own action (Return, Space, an Accessibility press) answers nothing; only onPersonPress does.
            if id == Self.notNowID { self?.answer(.declined) }
        }
        // A click aimed at what was there before this question is not taken.
        click.shown()
    }

    private func makePanel() -> CmuxFloatingDialogPanel {
        let panel = CmuxFloatingDialogPanel(identifier: Self.identifier + ".panel")
        panel.anchor = { [weak self] in self?.anchor() }
        panel.anchorsTrailing = true
        panel.ridesWithAnchor = true
        panel.isFloatingPanel = false
        panel.collectionBehavior = [.fullScreenAuxiliary, .ignoresCycle]
        // SECURITY: left out of screenshots, recordings, screen sharing and agents' captures.
        panel.sharingType = .none
        panel.personOnlyClick = click
        panel.onPersonPress = { [weak self] id in
            guard id == Self.addID else { return }
            // How long the person's mouse-up waited for the main thread: a card slow to go is told from a click not taken
            // (CmuxDialogPersonClick logs those).
            let waited = NSApp?.currentEvent.map { ProcessInfo.processInfo.systemUptime - $0.timestamp }
            self?.answer(.added)
            Self.log.notice("Add taken \(Int((waited ?? 0) * 1000), privacy: .public) ms after the person's mouse-up; the card is gone")
        }
        // Taken away some other way (the window closed): the question is declined, never left waiting.
        panel.onHide = { [weak self] in
            guard let self, !queue.isEmpty else { return }
            self.panel = nil
            answer(.declined)
        }
        return panel
    }

    /// The card: what is asked about, who signed it, who asked, and what Add gives it.
    static func spec(_ request: RemoteLayerApprovalRequest) -> CmuxDialogSpec {
        let signer = request.signer
        let signed = signer.teamID.map { team in RemoteLayerStrings.approvalSignedBy(signer.developer ?? team, team: team) }
            ?? RemoteLayerStrings.approvalBuiltHere
        let asked = switch request.requester {
        case .person: RemoteLayerStrings.approvalAskedByPerson
        case .insideCmux(let name): RemoteLayerStrings.approvalAskedInside(name)
        case .cmuxTerminal: RemoteLayerStrings.approvalAskedTerminal
        case .outsideCmux(let name): RemoteLayerStrings.approvalAskedOutside(name)
        }
        let gives = request.once ? RemoteLayerStrings.approvalOnceGives
            : request.changed ? RemoteLayerStrings.approvalChangedGives : RemoteLayerStrings.approvalGives
        let title = request.once ? RemoteLayerStrings.approvalOnceTitle(request.name)
            : request.changed ? RemoteLayerStrings.approvalChangedTitle(request.name) : RemoteLayerStrings.approvalTitle(request.name)
        let add = request.once ? RemoteLayerStrings.approvalShowOnce
            : request.changed ? RemoteLayerStrings.approvalAllowChange : RemoteLayerStrings.approvalAdd
        return CmuxDialogSpec(
            title: title,
            lines: [signed, asked, gives],
            fields: [.code(label: RemoteLayerStrings.approvalPathLabel, text: signer.path)],
            buttons: [CmuxDialogButton(id: addID, title: add, role: .default, personOnly: true),
                      CmuxDialogButton(id: notNowID, title: RemoteLayerStrings.approvalNotNow, role: .cancel)],
            icon: request.icon,
            identifier: identifier)
    }
}
