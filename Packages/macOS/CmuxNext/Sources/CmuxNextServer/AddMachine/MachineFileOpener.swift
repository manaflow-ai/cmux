import CmuxNextCompat
import CmuxNextWakeups
import Foundation
import Observation

/// `cmux file open --machine M --path P`: finds machine `M` and a pane of it a window shows, where the app
/// opens `P` in a file page read on `M`. `M` is a connected machine (its id or sidebar name) or an own Mac
/// joined by sign-in (its id, the Machines list's `joined:<id>`, its name or hostname), dialed first the
/// way its Machines row opens it. With no pane of `M` shown, a new workspace on it gives one.
/// Leo: "Own machines as good as Cloud".
@MainActor public struct MachineFileOpener<Pane> {
    /// How long a new workspace's pane may take to show in a window after the daemon made it.
    public static var paneLimit: Duration { .seconds(10) }

    /// Where a `--machine` name leads.
    public nonisolated enum Reach: Equatable, Sendable {
        /// A machine with a session here (its machine id).
        case connected(String)
        /// A joined Mac with no session yet: dial it first.
        case joined(JoinedMachine)
        /// More than one machine has the name; their ids. `byEnd`: one of them by the end of its id.
        case shared([String], byEnd: Bool = false)
        case unknown
    }

    /// The machines with a session here: machine id and sidebar name.
    let connected: @MainActor () -> [(id: String, name: String?)]
    /// The joined Macs, and a server's machine id to its joined machine's id (`SignedInMachineRoutes`).
    let joined: @MainActor () -> (machines: [JoinedMachine], byMachine: [String: String])
    /// Reads the joined Macs again (one joined since the list last read).
    let refreshJoined: @MainActor () async -> Void
    /// Dials a joined Mac (`SignedInMachineDial.open`) without a new workspace.
    let dial: @MainActor (JoinedMachine) async -> JoinedDialAnswer
    /// A pane of a machine id a window shows (the focused one first), nil when none or no such session.
    let shownPane: @MainActor (String) -> Pane?
    /// New Workspace on a machine id; false when it did not start.
    let newWorkspace: @MainActor (String) async -> Bool
    /// Whether the session of a machine id is connected now.
    let isLive: @MainActor (String) -> Bool
    /// Whether a dial of this Mac may go ahead, asked before it: a dial can put that Mac's question on its screen,
    /// so only the person here starts one (`JoinedMachine.askToOpen(among:)` for a program's).
    let mayDial: @MainActor (JoinedMachine) async -> Bool

    public init(connected: @escaping @MainActor () -> [(id: String, name: String?)],
                joined: @escaping @MainActor () -> (machines: [JoinedMachine], byMachine: [String: String]),
                refreshJoined: @escaping @MainActor () async -> Void, dial: @escaping @MainActor (JoinedMachine) async -> JoinedDialAnswer,
                shownPane: @escaping @MainActor (String) -> Pane?, newWorkspace: @escaping @MainActor (String) async -> Bool,
                isLive: @escaping @MainActor (String) -> Bool = { _ in true }, mayDial: @escaping @MainActor (JoinedMachine) async -> Bool) {
        self.connected = connected
        self.joined = joined
        self.refreshJoined = refreshJoined
        self.dial = dial
        self.shownPane = shownPane
        self.newWorkspace = newWorkspace
        self.isLive = isLive
        self.mayDial = mayDial
    }

    /// The pane of machine `name` to open the page in, or why there is none.
    public func pane(machine name: String) async -> Result<Pane, MachineFileOpenRefusal> {
        let machineID: String
        switch await open(machine: name) {
        case .success(let id): machineID = id
        case .failure(let refusal): return .failure(refusal)
        }
        if let pane = shownPane(machineID) { return .success(pane) }
        guard await newWorkspace(machineID) else { return .failure(.unreachable(name)) }
        return await shown(machineID, within: Self.paneLimit).map { .success($0) } ?? .failure(.noPane)
    }

    /// Opens machine `name`: its machine id once its session is here, dialing a joined Mac that has none or
    /// whose link is down (a person asks, so a Mac that refused before is asked again). It makes nothing on
    /// that machine and shows nothing in a window. `macsOnly`: one of the person's Macs, no other machine.
    public func open(machine name: String, macsOnly: Bool = false) async -> Result<String, MachineFileOpenRefusal> {
        var found = Self.reach(name, connected: connected(), joined: joined().machines, joinedByMachine: joined().byMachine)
        if found == .unknown {
            await refreshJoined()
            found = Self.reach(name, connected: connected(), joined: joined().machines, joinedByMachine: joined().byMachine)
        }
        let known = joined()
        let machine: JoinedMachine
        switch found {
        case .unknown: return .failure(.noMachine(name))
        case .shared(let ids, let byEnd): return .failure(.shared(name, ids, byEnd: byEnd))
        case .joined(let named): machine = named
        case .connected(let id):
            if macsOnly, !known.machines.contains(where: { $0.id == known.byMachine[id] && $0.opensAsMac }) { return .failure(.noMachine(name)) }
            guard !isLive(id), let down = known.byMachine[id].flatMap({ joined in known.machines.first { $0.id == joined } }) else { return .success(id) }
            machine = down
        }
        guard !macsOnly || machine.opensAsMac else { return .failure(.noMachine(name)) }
        guard await mayDial(machine) else { return .failure(.personOnly) }
        if let refusal = MachineFileOpenRefusal(answer: await dial(machine), name: machine.name) { return .failure(refusal) }
        return joined().byMachine.first { $0.value == machine.id }.map { .success($0.key) } ?? .failure(.unreachable(machine.name))
    }

    /// A pane of `machineID` once a window shows one, within `limit`: event-driven, on the panes and one deadline.
    func shown(_ machineID: String, within limit: Duration) async -> Pane? {
        let deadline = DialDeadline()
        let timer = DemandTimer(owner: "machines.file-open-pane")
        timer.schedule(after: limit) { @MainActor in deadline.passed = true }
        defer { timer.cancel() }
        let shownPane = shownPane
        for await done in ObservationStream({ () -> Bool in deadline.passed || shownPane(machineID) != nil }) where done { break }
        return shownPane(machineID)
    }

    /// The machine whose id is `name`, else the one whose name it is (any case) or whose id ends in it, as the rows show
    /// (``JoinedMachine/idEnd(_:among:)``): a connected machine, or a joined Mac, reached through its
    /// session when one is open (`joinedByMachine`: a server's machine id to the joined machine's id). A text two machines
    /// match is no answer, a host name never is (each machine reports its own), and a revoked machine is not there.
    public nonisolated static func reach(_ name: String, connected: [(id: String, name: String?)], joined: [JoinedMachine],
                                         joinedByMachine: [String: String]) -> Reach {
        let wanted = name.trimmingCharacters(in: .whitespaces)
        guard !wanted.isEmpty else { return .unknown }
        let joined = joined.filter { $0.state != .revoked }
        let session = { (machine: JoinedMachine) in connected.first { joinedByMachine[$0.id] == machine.id }.map { Reach.connected($0.id) } ?? .joined(machine) }
        if connected.contains(where: { $0.id == wanted }) { return .connected(wanted) }
        let bare = wanted.hasPrefix("joined:") ? String(wanted.dropFirst("joined:".count)) : wanted
        if let machine = joined.first(where: { $0.id == bare }) { return session(machine) }
        // As the rows show them: a name that only hides a character is the same name.
        let plain = { (name: String) in (JoinedMachine.plainName(name) ?? name).lowercased() }
        let folded = plain(wanted)
        // The end of an id, as the rows show it: it names its own machine, so a machine that has it as its name is a second match.
        let end = String(folded.drop { $0 == "." || $0 == " " })
        let ended = joined.filter { machine in
            let id = machine.id.lowercased()
            return id == end || (end.count >= JoinedMachine.idEndLength && id.hasSuffix(end))
        }
        // A text with the mark of an end is no name by itself: its machine may be gone, or not read yet.
        if ended.isEmpty, let line = JoinConsentRefusal.plainName(wanted), ["…", "⋯", "‥", ".."].contains(where: line.hasPrefix) { return .unknown }
        let fits = { (name: String) in plain(name) == folded || (!ended.isEmpty && plain(name) == end) }
        // A Mac with an open session is in both lists: it counts once, by its joined id.
        let named = joined.filter { machine in fits(machine.name) && !ended.contains { $0.id == machine.id } }
        var found = (ended + named).map { (id: $0.id, reach: session($0)) }
        for machine in connected where machine.name.map(fits) == true && !found.contains(where: { $0.reach == .connected(machine.id) }) {
            found.append((machine.id, .connected(machine.id)))
        }
        return found.count > 1 ? .shared(found.map(\.id), byEnd: !ended.isEmpty) : found.first?.reach ?? .unknown
    }
}

/// Why ``MachineFileOpener`` found no pane; ``message`` is the person's words.
public nonisolated enum MachineFileOpenRefusal: Error, Equatable, Sendable {
    case noMachine(String)
    case unreachable(String)
    case consent(String)
    /// More than one machine has the name; their ids. `byEnd`: one of them by the end of its id.
    case shared(String, [String], byEnd: Bool = false)
    /// A program asked, and the person here did not agree.
    case personOnly
    case noPane

    /// The refusal of a dial that did not open, nil when it opened.
    init?(answer: JoinedDialAnswer, name: String) {
        switch answer {
        case .opened: return nil
        case .consentRequired, .consentDeclined: self = .consent(name)
        case .unavailable: self = .unreachable(name)
        }
    }

    /// The control reply's error code.
    public var code: String {
        switch self {
        case .noMachine: "not_found"
        case .unreachable, .noPane, .personOnly: "unavailable"
        case .shared: "selector.ambiguous"
        case .consent: "consent.required"
        }
    }

    /// Nil for ``noPane``: the caller's own words for it.
    public var message: String? {
        switch self {
        case .noMachine(let name): String(format: Self.s("machineFileOpen.noMachine", "No machine is named “%@”."), name)
        case .unreachable(let name): String(format: Self.s("machineFileOpen.unreachable", "%@ can’t be reached right now."), name)
        case .consent(let name): String(format: Self.s("machineFileOpen.consent", "Allow this Mac on %1$@ first: open Settings > Devices there and turn on “%2$@”."), name,
                                                 JoinConsentStrings.title(.signedInMachines))
        case .shared(let name, let ids, let byEnd):
            String(format: byEnd ? Self.s("machineFileOpen.sharedEnd", "“%1$@” fits more than one machine, by name or by the end of its id. Use a full id: %2$@")
                : Self.s("machineFileOpen.shared", "More than one machine is named “%1$@”. Use an id: %2$@"), name, ids.joined(separator: ", "))
        case .personOnly: Self.s("machineFileOpen.personOnly", "Only you can open another of your Macs.")
        case .noPane: nil
        }
    }

    private static func s(_ key: StaticString, _ value: String.LocalizationValue) -> String {
        String(localized: key, defaultValue: value, table: "AddMachine", bundle: .localizedModule)
    }
}
