public import AppKit
public import CmuxNextActions
public import CmuxNextDesign
import Foundation
import os

/// More › Open Terminal on NAME and Run Command on NAME… in a Full Control Screen Sharing tab (Leo,
/// 2026-11-29: "oh and we should be able to just send commands to the remote machine by default, mac or
/// linux or windows"). A new workspace opens on that machine with one terminal, running the command when
/// one was typed and keeping its output.
///
/// It adds reach, not power (hq design remote-screen-share-zero-touch Z6): the way in is the one New
/// Workspace already uses. A connected session (Cloud, SSH, a server) is its own login. A joined machine
/// is dialed over its hub route (``SignedInMachineDial``): that machine answers the probe from its own
/// person's consent (acpmux `session_service.rs`) and writes the audit record, so nothing here opens a
/// terminal the sidebar's New Workspace could not.
@MainActor
public struct ViewedMachineTerminal {
    /// The joined machines (`cmux machine list`), the connected sessions by id and name, and which server
    /// session shows which joined machine.
    let machines: @MainActor () -> (joined: [JoinedMachine], connected: [(id: String, name: String?)], joinedByMachine: [String: String])
    /// The dial for a joined machine, whose New Workspace is `spawn`.
    let dial: @MainActor (_ spawn: @escaping @MainActor (String) -> Bool) -> SignedInMachineDial
    /// A workspace on a connected machine id, named, running the command; false when that machine is not connected.
    let spawn: @MainActor (_ machineID: String, _ name: String, _ command: String?) -> Bool
    /// Shows why it couldn't (a cmux dialog in the active window).
    let refuse: @MainActor (_ spec: CmuxDialogSpec) -> Void

    private static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "mac-screen.terminal")

    public init(machines: @escaping @MainActor () -> (joined: [JoinedMachine], connected: [(id: String, name: String?)], joinedByMachine: [String: String]),
                dial: @escaping @MainActor (@escaping @MainActor (String) -> Bool) -> SignedInMachineDial,
                spawn: @escaping @MainActor (String, String, String?) -> Bool,
                refuse: @escaping @MainActor (CmuxDialogSpec) -> Void) {
        self.machines = machines; self.dial = dial; self.spawn = spawn; self.refuse = refuse
    }

    /// The app's: its connected sessions and joined machines now, the workspace made by the app's
    /// `workspace.newOnMachine` (with `command` and `name`), refusals as a cmux dialog in `window`.
    public init(app connected: [(id: String, name: String?)], joined: [JoinedMachine], joinedByMachine: [String: String], window: NSWindow?,
                registry: ActionRegistry, dial: @escaping @MainActor (@escaping @MainActor (String) -> Bool) -> SignedInMachineDial) {
        self.init(machines: { (joined, connected, joinedByMachine) }, dial: dial,
                  spawn: { id, name, command in
                      var arguments: [String: ActionValue] = ["machine": .string(id), "name": .string(name)]
                      if let command { arguments["command"] = .string(command) }
                      return registry.perform("workspace.newOnMachine", invocation: ActionInvocation(arguments: arguments, origin: .user))
                  },
                  refuse: { CmuxDialogCenter.shared.present($0, in: window.map(CmuxDialogScope.window) ?? .app) { _ in } })
    }

    /// Opens the terminal on the machine named `name` (hub record `machineID`); its answer, for tests and probes.
    @discardableResult
    public func open(name: String, machineID: String?, command: String?) async -> JoinedDialAnswer {
        let known = machines()
        let viewed = ViewedMachine.match(name: name, machineID: machineID, joined: known.joined, connected: known.connected,
                                         joinedByMachine: known.joinedByMachine)
        Self.logger.info("open terminal on \(name, privacy: .public): \(String(describing: viewed), privacy: .public) command=\(command != nil)")
        let answer: JoinedDialAnswer
        switch viewed {
        case .connected(let id):
            answer = spawn(id, name, command) ? .opened : .unavailable("machine.notConnected")
        case .joined(let machine):
            answer = await dial { id in spawn(id, name, command) }.open(machine)
        case .unknown:
            answer = .unavailable("machine.unknown")
        }
        if let spec = Self.refusal(answer, name: name) { refuse(spec) }
        return answer
    }

    /// The dialog for an answer that did not open; nil when it opened.
    nonisolated static func refusal(_ answer: JoinedDialAnswer, name: String) -> CmuxDialogSpec? {
        let line: String
        switch answer {
        case .opened: return nil
        case .consentRequired:
            // retry-prompt-ok: the person allows this Mac on that machine first; the same open is refused until then
            line = String(format: String(localized: "viewedTerminal.consentRequired", defaultValue: "%@ asks its person first: allow this Mac there, then try again.",
                                         table: "AddMachine", bundle: .localizedModule), name)
        case .consentDeclined:
            line = String(format: String(localized: "viewedTerminal.consentDeclined", defaultValue: "%@ doesn’t allow terminals from this Mac.",
                                         table: "AddMachine", bundle: .localizedModule), name)
        case .unavailable("machine.unknown"):
            // retry-prompt-ok: the person adds the machine in Settings first; the same open is refused until then
            line = String(format: String(localized: "viewedTerminal.unknown", defaultValue: "%@ isn’t one of your machines in cmux yet. Add it in Settings › Devices, then try again.",
                                         table: "AddMachine", bundle: .localizedModule), name)
        case .unavailable:
            // retry-prompt-ok: a later open makes a new workspace on that machine (and runs the typed command there, from
            // Run Command), so it is the person's call, never done on its own when the machine connects
            line = String(format: String(localized: "viewedTerminal.notConnected", defaultValue: "cmux on %@ isn’t connected right now. Try again in a moment.",
                                         table: "AddMachine", bundle: .localizedModule), name)
        }
        let title = String(format: String(localized: "viewedTerminal.failedTitle", defaultValue: "Couldn’t open a terminal on %@",
                                          table: "AddMachine", bundle: .localizedModule), name)
        return CmuxDialogSpec(title: title, lines: [line], buttons: [.ok()], identifier: "cmux.dialog.viewedTerminal.refused")
    }
}
