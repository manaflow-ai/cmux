public import AppKit
public import CmuxNextControl
import CmuxNextDesign
import CmuxNextWakeups

/// cmux's card for a program that asks for part of the control socket's sensitive tier (``ControlSensitiveTier``): it
/// names the program the kernel shows behind the request (its icon, name and signer, where it runs, and what it asked
/// for), as macOS names an app that asks to automate another. It comes in at the top right of the window, under its
/// title bar, and belongs to that window: it never shows over other apps and never takes the keyboard from the person.
///
/// SECURITY: Allow answers only the person's own click on it (``CmuxDialogPersonClick``: no key, no Accessibility
/// press, no click another process posts, none begun right after the card showed), and the card is left out of every
/// capture and screen share, so no program sees the button it would aim at. Don't Allow takes any press. One question
/// shows at a time, in the order asked; the same program asking for the same thing again waits on the same card. A
/// question no one answers ends after ``lifetime``.
@MainActor
public final class SocketConsentPrompt {
    /// The window the card shows in (the app's active main window).
    public var anchor: @MainActor () -> NSWindow? = { nil }
    /// SECURITY: whether an event is the person's own input; with none set, none is, and no click allows.
    public var isPersonEvent: @MainActor (NSEvent) -> Bool = { _ in false }
    /// How long a question waits for an answer: past this the program reads `timed_out`.
    public var lifetime: Duration = .seconds(180)

    private struct Pending {
        let id: Int
        let question: ControlConsentQuestion
        var waiters: [CheckedContinuation<ControlConsentAnswer, Never>]
    }

    private var queue: [Pending] = []
    private var nextID = 0
    private var panel: CmuxFloatingDialogPanel?
    private let click = CmuxDialogPersonClick(activationDelay: { NSEvent.doubleClickInterval })
    private let expiry = DemandTimer(owner: "socket-consent.expiry")

    static let allowID = "allow"
    static let dontAllowID = "dontAllow"
    static let identifier = "socketConsent"

    /// Shows the card for a question, or takes it away (nil); tests replace it.
    public var present: @MainActor (ControlConsentQuestion?) -> Void = { _ in }

    public init() {
        click.isPersonEvent = { [weak self] in self?.isPersonEvent($0) ?? false }
        present = { [weak self] question in self?.draw(question) }
    }

    /// The question on screen now (the debug socket, tests).
    public var shown: ControlConsentQuestion? { queue.first?.question }

    /// Asks the person; their answer, or ``ControlConsentAnswer/timedOut``.
    public func ask(_ question: ControlConsentQuestion) async -> ControlConsentAnswer {
        await withCheckedContinuation { waiter in
            if let index = queue.firstIndex(where: { $0.question.identity == question.identity && $0.question.use == question.use }) {
                queue[index].waiters.append(waiter)
                return
            }
            nextID += 1
            queue.append(Pending(id: nextID, question: question, waiters: [waiter]))
            if queue.count == 1 { showFirst() }
        }
    }

    /// The person's answer to the question shown, or the timeout's; then the next question.
    public func answer(_ answer: ControlConsentAnswer, id: Int? = nil) {
        guard let first = queue.first, id == nil || id == first.id else { return }
        queue.removeFirst()
        expiry.cancel()
        first.waiters.forEach { $0.resume(returning: answer) }
        showFirst()
    }

    private func showFirst() {
        present(queue.first?.question)
        guard let first = queue.first else { return }
        let id = first.id
        expiry.schedule(after: lifetime) { @MainActor [weak self] in self?.answer(.timedOut, id: id) }
    }

    private func draw(_ question: ControlConsentQuestion?) {
        guard let question else {
            panel?.onHide = nil
            panel?.hide()
            panel = nil
            return
        }
        let panel = self.panel ?? makePanel()
        self.panel = panel
        panel.show(Self.spec(question, icon: Self.icon(question.program))) { [weak self] id in
            // SECURITY: Allow's own action (Return, Space, an Accessibility press) answers nothing; only onPersonPress does.
            if id == Self.dontAllowID { self?.answer(.declined) }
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
            if id == Self.allowID { self?.answer(.allowed) }
        }
        // Taken away some other way (the window closed): the question is declined, never left waiting.
        panel.onHide = { [weak self] in
            guard let self, !queue.isEmpty else { return }
            self.panel = nil
            answer(.declined)
        }
        return panel
    }

    /// The card: who asks (signer, where it runs, the script an interpreter runs), what for, and that cmux remembers.
    static func spec(_ question: ControlConsentQuestion, icon: Data?) -> CmuxDialogSpec {
        let program = question.program
        let lines = [question.signerLine, question.originLine, question.interpreterLine, ControlConsentQuestion.rememberedLine]
            .compactMap { $0 }.filter { !$0.isEmpty }
        var fields: [CmuxDialogField] = [.code(label: ControlConsentQuestion.programLabel, text: program.path)]
        if let script = program.script { fields.append(.code(label: ControlConsentQuestion.runningLabel, text: script)) }
        fields.append(.code(label: ControlConsentQuestion.requestLabel, text: question.request))
        return CmuxDialogSpec(
            title: question.use.title(program: program.name, request: question.request),
            lines: lines,
            fields: fields,
            buttons: [CmuxDialogButton(id: allowID, title: ControlConsentQuestion.allowTitle, role: .default, personOnly: true),
                      CmuxDialogButton(id: dontAllowID, title: ControlConsentQuestion.dontAllowTitle, role: .cancel)],
            icon: icon,
            identifier: identifier)
    }

    /// The program's icon as PNG: its app's, else the system's for its file.
    static func icon(_ program: ControlCallerProgram) -> Data? {
        let path = program.appPath ?? program.path
        // No stat on the main actor: a file that is gone gets the system's generic icon.
        guard !path.isEmpty else { return nil }
        let image = NSWorkspace.shared.icon(forFile: path)
        image.size = NSSize(width: 64, height: 64)
        guard let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff) else { return nil }
        return bitmap.representation(using: .png, properties: [:])
    }
}
