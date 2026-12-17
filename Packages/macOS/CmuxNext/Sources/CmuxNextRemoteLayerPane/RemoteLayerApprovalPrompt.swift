public import AppKit
public import CmuxNextControl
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
    /// What the helper asks to use of cmux itself, which the answer grants: the card says so in one more sentence.
    public var access: ControlHelperAccess?
    /// A helper already added asks for `access`: the answer changes its level and nothing else.
    public var widening: Bool

    public init(signer: RemoteLayerHelperSigner, name: String, changed: Bool, once: Bool = false, requester: RemoteLayerApprovalRequester,
                icon: Data?, access: ControlHelperAccess? = nil, widening: Bool = false) {
        self.access = access
        self.widening = widening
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
/// declined within ``declineMemory`` is answered no without a card, so asking cannot wear the person down. A question no
/// one answers ends after ``lifetime``.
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

    private struct Pending {
        let id: Int
        let request: RemoteLayerApprovalRequest
        var waiters: [CheckedContinuation<RemoteLayerApprovalAnswer, Never>]
    }

    private var queue: [Pending] = []
    private var nextID = 0
    private var declined: [String: ContinuousClock.Instant] = [:]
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

    /// Asks the person about `request`; their answer, or ``RemoteLayerApprovalAnswer/timedOut``.
    public func ask(_ request: RemoteLayerApprovalRequest) async -> RemoteLayerApprovalAnswer {
        if request.requester != .person, let at = declined[request.signer.cdhash], ContinuousClock.now - at < declineMemory {
            return .declinedRecently
        }
        return await withCheckedContinuation { waiter in
            // The same question from the same asker waits for the same answer. A word for one start is never shared,
            // and one asker's card never answers another's: an answer starts only what the card said asked
            // (review of #79207: a program's opens joined the person's Show Once card, and its one click opened them all).
            if !request.once, let index = queue.firstIndex(where: {
                !$0.request.once && $0.request.signer == request.signer && $0.request.changed == request.changed
                    && $0.request.requester == request.requester && $0.request.access == request.access
                    && $0.request.widening == request.widening
            }) {
                queue[index].waiters.append(waiter)
                return
            }
            nextID += 1
            queue.append(Pending(id: nextID, request: request, waiters: [waiter]))
            if queue.count == 1 { showFirst() }
        }
    }

    /// The person's answer to the question shown, or the timeout's; then the next question.
    func answer(_ answer: RemoteLayerApprovalAnswer, id: Int? = nil) {
        guard let first = queue.first, id == nil || id == first.id else { return }
        queue.removeFirst()
        expiry.cancel()
        if answer == .declined { declined[first.request.signer.cdhash] = .now }
        first.waiters.forEach { $0.resume(returning: answer) }
        showFirst()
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

    /// Every word the card for `request` shows: its title, its paragraphs, its buttons.
    static func words(_ request: RemoteLayerApprovalRequest) -> [String] {
        let card = spec(request)
        return [card.title] + card.lines + card.buttons.map(\.title)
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
        var gives = request.once ? RemoteLayerStrings.approvalOnceGives
            : request.changed ? RemoteLayerStrings.approvalChangedGives : RemoteLayerStrings.approvalGives
        var title = request.once ? RemoteLayerStrings.approvalOnceTitle(request.name)
            : request.changed ? RemoteLayerStrings.approvalChangedTitle(request.name) : RemoteLayerStrings.approvalTitle(request.name)
        var add = request.once ? RemoteLayerStrings.approvalShowOnce
            : request.changed ? RemoteLayerStrings.approvalAllowChange : RemoteLayerStrings.approvalAdd
        // Access to cmux itself is one more sentence on the same card, never a card or a step of its own; only a
        // helper already added that asks for more gets a question about that alone.
        switch (request.access, request.widening, request.once) {
        case (nil, _, _): break
        case (.see?, true, _): (title, gives, add) = (RemoteLayerStrings.approvalAccessTitleSee(request.name), RemoteLayerStrings.approvalAccessSee, RemoteLayerStrings.approvalAllow)
        case (.control?, true, _): (title, gives, add) = (RemoteLayerStrings.approvalAccessTitleControl(request.name), RemoteLayerStrings.approvalAccessControl, RemoteLayerStrings.approvalAllow)
        case (_, false, true): gives += " " + RemoteLayerStrings.approvalOnceNoAccess
        case (.see?, false, false): gives += " " + RemoteLayerStrings.approvalGivesSee
        case (.control?, false, false): gives += " " + RemoteLayerStrings.approvalGivesControl
        }
        return CmuxDialogSpec(
            title: title,
            // Two short paragraphs: who it is and who asked, then what it gets.
            lines: [signed + " " + asked, gives],
            fields: [.code(label: RemoteLayerStrings.approvalPathLabel, text: signer.path)],
            buttons: [CmuxDialogButton(id: addID, title: add, role: .default, personOnly: true),
                      CmuxDialogButton(id: notNowID, title: RemoteLayerStrings.approvalNotNow, role: .cancel)],
            icon: request.icon,
            identifier: identifier)
    }
}
