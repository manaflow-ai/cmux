import AppKit
import CmuxNextDesign

/// What the Invite dialog holds, as classic's: the addresses, the role, and what the team's plan still allows.
nonisolated struct ClassicCloudInvite: Equatable, Sendable {
    nonisolated struct Seats: Equatable, Sendable {
        var canInvite = true
        /// The plan's members and how many are free; nil: no limit.
        var limit, open: Int?
    }

    nonisolated enum Status: Equatable, Sendable { case none, sent([String]), linkCopied, failed(String) }

    var text = ""
    var isAdmin = false
    var isWorking = false
    var seats: Seats?
    var status = Status.none

    /// The typed addresses, each once, in order.
    var emails: [String] {
        var seen = Set<String>()
        return text.split { ", ;\n".contains($0) }.map(String.init).filter { seen.insert($0.lowercased()).inserted }
    }

    var canSend: Bool { !isWorking && !emails.isEmpty && seats?.canInvite ?? true && seats?.open != 0 }

    /// The line under the field.
    var note: (text: String, warns: Bool)? {
        switch status {
        case .sent(let emails): return (ClassicCloudStrings.inviteSent(ListFormatter.localizedString(byJoining: emails)), false)
        case .linkCopied: return (ClassicCloudStrings.inviteLinkCopied, false)
        case .failed(let reason): return (reason, true)
        case .none: break
        }
        guard let seats else { return nil }
        guard seats.canInvite else { return (ClassicCloudStrings.inviteNotAdmin, false) }
        guard let limit = seats.limit, let open = seats.open else { return nil }
        return open == 0 ? (ClassicCloudStrings.inviteSeatsFull, true) : (ClassicCloudStrings.inviteSeatsOpen(open, of: limit), false)
    }

    /// Keeps the addresses that could not be asked in the field.
    mutating func sent(failed: [String]) {
        let asked = emails, refused = Set(failed.map { $0.lowercased() })
        text = asked.filter { refused.contains($0.lowercased()) }.joined(separator: ", ")
        status = failed.isEmpty ? .sent(asked) : .failed(ClassicCloudStrings.inviteFailed(ListFormatter.localizedString(byJoining: failed)))
    }
}

/// Invite, from the pane's header: addresses, a role and Send Invite, or a link to copy.
final class ClassicCloudInviteCard: ClassicCloudCard, NSTextFieldDelegate {
    struct Actions {
        var seats: @MainActor () async -> ClassicCloudInvite.Seats?
        var send: @MainActor (_ emails: [String], _ asAdmin: Bool) async throws -> [String]
        var link: @MainActor () async throws -> String
        var copy: @MainActor (String) -> Void
        var errorText: @MainActor (any Error) -> String
        var manage: @MainActor () -> Void
    }

    private(set) var form = ClassicCloudInvite()
    private let actions: Actions
    private let emailField = ClassicCloudCard.field(ClassicCloudStrings.inviteEmails, label: ClassicCloudStrings.inviteEmails, identifier: "cmux.classicCloud.invite.emails")
    private lazy var rolePopup = Self.popup(ClassicCloudStrings.inviteRole, identifier: "cmux.classicCloud.invite.role", target: self, action: #selector(pickRole))
    private let noteLabel = ClassicCloudCard.label("", font: Typography.caption, ink: .secondary, lines: 2)
    private lazy var linkButton = quiet("link", ClassicCloudStrings.inviteCopyLink, #selector(copyLink))
    private lazy var manageButton = quiet("manage", ClassicCloudStrings.inviteManage, #selector(manage))
    private var loading: Task<Void, Never>?

    init(team: String, actions: Actions) {
        self.actions = actions
        super.init(title: ClassicCloudStrings.inviteTo(team), identifier: "cmux.classicCloud.invite.dialog")
        add(Self.label(ClassicCloudStrings.inviteHelp, ink: .secondary, lines: 2))
        emailField.delegate = self
        for role in [ClassicCloudStrings.inviteMember, ClassicCloudStrings.inviteAdmin] { rolePopup.addItem(withTitle: role) }
        let row = NSStackView(views: [Self.box(emailField), rolePopup])
        row.spacing = Metrics.space3
        add(row)
        // Two lines of room always, so an answer moves nothing.
        noteLabel.heightAnchor.constraint(equalToConstant: ceil(NSLayoutManager().defaultLineHeight(for: Typography.caption)) * 2).isActive = true
        add(noteLabel)
        finish(accept: ClassicCloudStrings.inviteSend, cancel: ClassicCloudStrings.done, leading: [linkButton, manageButton])
        show()
    }

    private func quiet(_ id: String, _ title: String, _ action: Selector) -> CmuxDialogButtonView {
        CmuxDialogButtonView(CmuxDialogButton(id: id, title: title, role: .normal), hint: nil, quiet: true, target: self, action: action)
    }

    override var firstField: NSView? { emailField }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil, loading == nil else { return }
        // task-owner: this dialog; one read of the team's plan, bounded by its call's deadline.
        loading = Task { [weak self, actions] in
            let seats = await actions.seats()
            self?.form.seats = seats
            self?.show()
        }
    }

    /// Send keeps the dialog open, with its answer, for the next address.
    override func accepts() -> Bool {
        if form.canSend { work { [actions, form] in try await actions.send(form.emails, form.isAdmin) } then: { $0.sent(failed: $1) } }
        return false
    }

    private func work<Answer>(_ call: @escaping @MainActor () async throws -> Answer, then: @escaping @MainActor (inout ClassicCloudInvite, Answer) -> Void) {
        (form.isWorking, form.status) = (true, .none)
        show()
        // task-owner: one press, bounded by its call's deadline.
        Task {
            do {
                let answer = try await call()
                then(&form, answer)
            } catch { form.status = .failed(actions.errorText(error)) }
            form.isWorking = false
            emailField.stringValue = form.text
            show()
        }
    }

    private func show() {
        let canInvite = form.seats?.canInvite ?? true
        for control in [emailField, rolePopup, linkButton] as [NSControl] { control.isEnabled = canInvite && !form.isWorking }
        acceptButton?.isEnabled = form.canSend
        noteLabel.stringValue = form.note?.text ?? ""
        noteLabel.ink = form.note?.warns == true ? .danger : .secondary
    }

    func controlTextDidChange(_ notification: Notification) {
        (form.text, form.status) = (emailField.stringValue, .none)
        show()
    }

    @objc private func pickRole() { form.isAdmin = rolePopup.indexOfSelectedItem == 1 }

    @objc private func copyLink() {
        work { [actions] in try await actions.link() } then: { [actions] form, url in
            actions.copy(url)
            form.status = .linkCopied
        }
    }

    @objc private func manage() {
        close()
        actions.manage()
    }
}
