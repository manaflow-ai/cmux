public import AppKit
public import CmuxNextActions
public import CmuxNextDesign

/// The person's yes before a Cloud machine change an agent or a script asked for (restore, fork, snapshot
/// delete), as a create's request asks first. Which changes ask, and whether one that ran toasts, is Rust's
/// `cloud_handler_change_gate` (cmux-cloud-handlers `decide::change_gate`): a resize or snapshot of the person's own
/// machine never asks, and ``notice(_:)`` is only its record (the app log), not a toast. cmux-platform holds such a
/// change for a person's approval; the App sends it only as the person's own, through the approval
/// loop, so nothing is sent until they click Allow. The App lists ``identifier`` as user-only
/// (DebugDialog), so automation never answers it. Keys live in Resources/Cloud.xcstrings with every app locale.
public struct CloudChangeRequest {
    /// The machine's name, when the change has one.
    public var machine: String?
    /// The change's arguments as the agent or script asked them (`size: large`), shown so the person sees what they allow.
    public var asked: [String: String]

    public init(machine: String? = nil, asked: [String: String] = [:]) {
        self.machine = machine
        self.asked = asked
    }

    /// The request for an action's `arguments` (their string and integer values), on the machine named `machine`.
    public init(machine: String?, arguments: [String: ActionValue]) {
        self.init(machine: machine, asked: arguments.compactMapValues { $0.stringValue ?? $0.intValue.map(String.init) })
    }

    public static let identifier = "cmux.dialog.cloud.changeRequest"

    /// What was asked, one line each in key order, in the person's words: a disk with its unit ("Disk: 128 GB"),
    /// a size named ("Size: medium"), any other argument as given.
    public var askedLines: [String] {
        asked.keys.sorted().map { key in
            let value = asked[key] ?? ""
            switch key {
            case "disk": return String(format: String(localized: "cloud.changeRequest.disk", defaultValue: "Disk: %@ GB", table: "Cloud", bundle: .localizedModule), value)
            case "size": return String(format: String(localized: "cloud.changeRequest.size", defaultValue: "Size: %@", table: "Cloud", bundle: .localizedModule), value)
            default: return "\(key): \(value)"
            }
        }
    }

    /// The record of such a change once it ran: `title` (the action's palette title), then the machine and what was asked.
    public func notice(_ title: String) -> String {
        let name = title.hasSuffix("…") ? String(title.dropLast()) : title
<<<<<<< Updated upstream
        let details = (machine.map { [$0] } ?? []) + askedLines
=======
        let details = (machine.map { [$0] } ?? []) + asked.keys.sorted().map { "\($0): \(asked[$0] ?? "")" }
>>>>>>> Stashed changes
        return String(format: String(localized: "cloud.changeRequest.notice", defaultValue: "%1$@ by an agent or a script: %2$@", table: "Cloud", bundle: .localizedModule),
                      name, details.joined(separator: ", "))
    }

    /// Once `action`'s change ran: `record` keeps ``notice(_:)`` (the app log), and only a change whose gate says
    /// `toast` (none today: Rust's `decide::change_gate`) interrupts the person with it in `window`. The run's own
    /// answer and the machine's row already say it ran.
    @MainActor public func noticed(_ action: String, title: String, toast: Bool, in window: NSWindow?, record: (String) -> Void) {
        let notice = notice(title)
        record(notice)
        guard toast, let window else { return }
        CmuxToastCenter.shared.showNotice(notice, id: "cloud-change-" + action, in: window)
    }
    /// The id of the button that says yes.
    public static let accept = "allow"

    /// `title`: the asked action's own name (its palette title).
    public func spec(_ title: String) -> CmuxDialogSpec {
        CmuxDialogSpec(
            title: title,
            lines: [String(localized: "cloud.changeRequest.body", defaultValue: "Asked by an agent or a script. A Cloud machine change can count against your Cloud plan.", table: "Cloud", bundle: .localizedModule)]
                + (machine.map { [String(format: String(localized: "cloud.changeRequest.machine", defaultValue: "Machine: %@", table: "Cloud", bundle: .localizedModule), $0)] } ?? [])
<<<<<<< Updated upstream
                + askedLines,
=======
                + asked.keys.sorted().map { "\($0): \(asked[$0] ?? "")" },
>>>>>>> Stashed changes
            buttons: [.cancel(String(localized: "cloud.changeRequest.decline", defaultValue: "Don't Allow", table: "Cloud", bundle: .localizedModule)),
                      CmuxDialogButton(id: Self.accept, title: String(localized: "cloud.changeRequest.accept", defaultValue: "Allow", table: "Cloud", bundle: .localizedModule), role: .default)],
            identifier: Self.identifier)
    }

    /// True only for the person's click on Allow; no window answers false.
    @MainActor public func allowed(_ title: String, in window: NSWindow?) async -> Bool {
        guard let window else { return false }
        return await CmuxDialogCenter.shared.present(spec(title), in: .window(window)).button == Self.accept
    }

    /// ``allowed(_:in:)`` that also tells `shown` the dialog's id (CmuxDialogCenter's, as `cmux debug dialog`
    /// lists it) as soon as it is shown, so an agent's or a script's run can answer that it waits for the person.
    @MainActor public func allowed(_ title: String, in window: NSWindow?, shown: @escaping @MainActor (Int) -> Void) async -> Bool {
        guard let window else { return false }
        let spec = spec(title)
        return await withCheckedContinuation { continuation in
            let id = CmuxDialogCenter.shared.present(spec, in: .window(window)) { answer in
                continuation.resume(returning: answer.button == Self.accept)
            }
            shown(id)
        }
    }

    /// The yes a change waits for: a person's own run (`person`) is theirs; an agent's or a script's asks in the window
    /// `window` answers when it runs (``allowed(_:in:shown:)``, `shown` told the dialog's id; without it ``allowed(_:in:)``).
    public func asking(_ title: String, person: Bool, in window: @escaping @MainActor () -> NSWindow?,
                       shown: (@MainActor (Int) -> Void)? = nil) -> @MainActor () async -> Bool {
        {
            guard !person else { return true }
            guard let shown else { return await allowed(title, in: window()) }
            return await allowed(title, in: window(), shown: shown)
        }
    }

    /// What an agent's or a script's run answers when the person chose Don't Allow.
    public static var declined: String {
        String(localized: "cloud.changeRequest.declined", defaultValue: "Don't Allow was chosen in the cmux window; nothing changed.", table: "Cloud", bundle: .localizedModule)
    }
}
