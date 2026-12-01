public import AppKit
public import CmuxNextActions
public import CmuxNextDesign
import CmuxNextWakeups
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
        var answer = await ask(viewed, name: name, command: command)
        // A machine that isn't connected yet is asked again by itself, 1 s then 2 s apart, before the dialog says so.
        var asks = 1
        var backoff = Backoff(initial: .seconds(1), maximum: .seconds(2), jitter: 0)
        while Self.askedAgain(answer), asks < Self.asks {
            Self.logger.info("open terminal on \(name, privacy: .public): not connected, asking again (\(asks + 1) of \(Self.asks))")
            do { try await backoff.wait(owner: "ViewedMachineTerminal.open") } catch { break }
            asks += 1
            answer = await ask(viewed, name: name, command: command)
        }
        if let spec = Self.refusal(answer, name: name) { refuse(spec) }
        return answer
    }

    /// How many times a not-connected machine is asked before the dialog: 3 tries over 3 s, as its line says.
    nonisolated static let asks = 3

    /// An answer a later ask may change: the machine is known but not connected right now.
    nonisolated static func askedAgain(_ answer: JoinedDialAnswer) -> Bool {
        if case .unavailable(let reason) = answer { return reason != "machine.unknown" }
        return false
    }

    private func ask(_ viewed: ViewedMachine, name: String, command: String?) async -> JoinedDialAnswer {
        switch viewed {
        case .connected(let id):
            spawn(id, name, command) ? .opened : .unavailable("machine.notConnected")
        case .joined(let machine):
            await dial { id in spawn(id, name, command) }.open(machine)
        case .unknown:
            .unavailable("machine.unknown")
        }
    }

    /// The dialog for an answer that did not open; nil when it opened.
    nonisolated static func refusal(_ answer: JoinedDialAnswer, name: String) -> CmuxDialogSpec? {
        let line: String
        switch answer {
        case .opened: return nil
        case .consentRequired:
            // retry-prompt-ok: only that machine's person can allow this Mac; opening again after is the person's own ask.
            line = String(format: String(localized: "viewedTerminal.consentRequired", defaultValue: "%@ asks its person first: allow this Mac there, then try again.",
                                         table: "AddMachine", bundle: .localizedModule), name)
        case .consentDeclined:
            line = String(format: String(localized: "viewedTerminal.consentDeclined", defaultValue: "%@ doesn’t allow terminals from this Mac.",
                                         table: "AddMachine", bundle: .localizedModule), name)
        case .unavailable("machine.unknown"):
            // retry-prompt-ok: only the person can add the machine to their devices; nothing here can do it for them.
            line = String(format: String(localized: "viewedTerminal.unknown", defaultValue: "%@ isn’t one of your machines in cmux yet. Add it in Settings › Devices, then try again.",
                                         table: "AddMachine", bundle: .localizedModule), name)
        case .unavailable:
            line = String(format: String(localized: "viewedTerminal.notConnected", defaultValue: "cmux on %@ isn’t connected: 3 tries over 3 s got no answer.",
                                         table: "AddMachine", bundle: .localizedModule), name)
        }
        let title = String(format: String(localized: "viewedTerminal.failedTitle", defaultValue: "Couldn’t open a terminal on %@",
                                          table: "AddMachine", bundle: .localizedModule), name)
        return CmuxDialogSpec(title: title, lines: [line], buttons: [.ok()], identifier: "cmux.dialog.viewedTerminal.refused")
    }
}
