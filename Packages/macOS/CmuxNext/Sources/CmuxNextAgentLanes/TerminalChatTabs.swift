import CmuxAgentBrands
public import CmuxNextAgentActivity
public import CmuxNextAgentPane
public import CmuxNextCompat
public import CmuxNextDaemon
import CmuxNextHistory
public import CmuxNextTabs
public import Foundation

/// What Toggle Terminal and Chat keeps of a conversation's tabs (the app's `TerminalChatHandler`): the terminal each
/// hand-off opened, the take overs under way, and the look a terminal's tab keeps while the conversation changes its
/// tab. It reads no app state: the handler passes the tabs and the lanes in.
@MainActor
public final class TerminalChatTabs {
    /// A tab's title and icon, on one machine. `run`: the chat whose conversation the tab shows, when it reads as that
    /// chat for as long as it runs it (the chat's title now wins over `title`, the one at the switch).
    public struct Face: Equatable {
        public var title: String, icon: TabIcon, machine: String, run: String?

        public init(title: String, icon: TabIcon, machine: String, run: String? = nil) {
            (self.title, self.icon, self.machine, self.run) = (title, icon, machine, run)
        }
    }

    /// A terminal tab on its machine. A tab id alone names no tab: a forked workspace keeps its ids on another machine.
    public struct Holder: Codable, Equatable, Sendable {
        public var tab: String, machine: String

        public init(tab: String, machine: String) {
            (self.tab, self.machine) = (tab, machine)
        }
    }

    /// The terminal tab the last hand-off of a session opened, by `harness:session`: the one that runs the conversation
    /// among the terminals that report it (`TerminalChatRules.holderFirst`), and the conversation's own tab, which
    /// closes when the chat takes its place again. Kept past the hand-off's own record, which ends when the terminal
    /// reports the session, and past a relaunch (a restored terminal keeps its tab id), so a terminal a hand-off
    /// opened is still that after an update.
    public var holders: [String: Holder] = [:] {
        didSet {
            guard oldValue != holders else { return }
            // Bounded: an entry goes when its terminal closes for the chat, but a terminal the person closed leaves one behind.
            // The entries this change set stay (the hand-off under way reads its own); the others go by key.
            if holders.count > Self.holdersKept {
                let set = holders.filter { oldValue[$0.key] != $0.value }
                let rest = holders.filter { set[$0.key] == nil }.sorted { $0.key < $1.key }.suffix(max(0, Self.holdersKept - set.count))
                holders = set.merging(rest.map { ($0.key, $0.value) }) { now, _ in now }
            }
            // A plain property list (at most `holdersKept` short pairs): no encoder runs on the main actor.
            defaults.set(holders.mapValues { ["tab": $0.tab, "machine": $0.machine] }, forKey: Self.holdersKey)
        }
    }
    /// The conversation has one tab, which changes its content (user 2026-12-03: "a more seamless change of tabs, right
    /// now there is a quick tab that opens as a terminal"). The cell is one (the app's `NewTabSlot.placing(replacing:)`);
    /// this is its look, by the terminal's surface:
    /// - A hand-off's terminal reads as its chat does while its agent runs the conversation: one conversation, one
    ///   name. Its own look is a new shell's at first (its folder, the terminal icon, for about a second), then what
    ///   its agent calls its session (Claude Code: `claude-1-jolly-pony` for a chat named "claude one").
    /// - A terminal whose chat takes the conversation back reads as it did at the switch until its tab closes. Its
    ///   agent ends first, so its own title is its folder for the frames before the chat's tab takes its cell.
    /// Read by the one title rule (the app's `TabTitleResolver.page`), one key each (`ObservedMap`), and so by the
    /// sidebar row of each workspace with a tab on that surface. Written by ``wear(_:on:)`` alone.
    private let faces = ObservedMap<SurfaceID, Face>(sparse: true)
    /// The surfaces whose look is a chat's (``Face/run``), by that chat: ``surfaces(wearing:)``.
    private var wearing: [String: Set<SurfaceID>] = [:]
    /// Where a changed look names its surface (``WorkspaceRowChanges``).
    public let rows: WorkspaceRowChanges
    /// The conversations (`harness:session`) a chat takes from a terminal right now (the handler's `takeOver`).
    private var taking: Set<String> = []
    private let defaults: UserDefaults
    private static let holdersKey = "cmux.agent-tabs.terminal-holders"
    public static let holdersKept = 200

    public init(defaults: UserDefaults, rows: WorkspaceRowChanges) {
        (self.defaults, self.rows) = (defaults, rows)
        if let saved = defaults.dictionary(forKey: Self.holdersKey) as? [String: [String: String]] {
            holders = saved.compactMapValues { pair in pair["tab"].flatMap { tab in pair["machine"].map { Holder(tab: tab, machine: $0) } } }
        }
    }

    #if DEBUG
    /// Looks that are reported to nobody (tests).
    public convenience init(defaults: UserDefaults) { self.init(defaults: defaults, rows: WorkspaceRowChanges()) }
    #endif

    /// The one place a look is written: the terminal on `surface` reads as `face` (nil: as itself). A look that is
    /// another one is stored, kept in ``surfaces(wearing:)``, and its surface is named, for the rows of the
    /// workspaces with a tab on it; the same look again does nothing.
    private func wear(_ face: Face?, on surface: SurfaceID) {
        let before = faces[surface]
        guard before != face else { return }
        if let run = before?.run {
            wearing[run]?.remove(surface)
            if wearing[run]?.isEmpty == true { wearing[run] = nil }
        }
        faces[surface] = face
        if let run = face?.run { wearing[run, default: []].insert(surface) }
        rows.changed(surface: surface.rawValue)
    }

    /// The terminals that read as chat `run` now (an acpmux run's id, the session id its lane is keyed by): the title
    /// each shows is that chat's lane's (``title(of:lane:named:)``), so a change of that lane concerns the rows of
    /// the workspaces with a tab on one of these surfaces too. No pass over the looks.
    public func surfaces(wearing run: String) -> Set<SurfaceID> { wearing[run] ?? [] }

    /// The conversation (`harness:session`) whose last hand-off opened terminal `tab` of `machine`, when one did.
    /// `machine` is asked only for a tab id a hand-off recorded.
    public func conversation(heldBy tab: String, machine: @autoclosure () -> String?) -> (harness: String, session: String)? {
        guard let entry = holders.first(where: { $0.value.tab == tab }), entry.value.machine == machine(),
              let cut = entry.key.firstIndex(of: ":") else { return nil }
        return (String(entry.key[..<cut]), String(entry.key[entry.key.index(after: cut)...]))
    }

    /// Whether a take over of conversation `key` may start: none runs for it. It runs until ``ends(_:)``. A second
    /// Switch to Chat before the first has its answer (the menu twice, the menu and the chat's banner) does nothing.
    public func begins(_ key: String) -> Bool { taking.insert(key).inserted }
    public func ends(_ key: String) { taking.remove(key) }

    /// The look terminal `tab` keeps for now, if it keeps one. `machine`: the tab's, asked only for a kept look.
    public func face(of tab: TabModel, machine: @autoclosure () -> String?) -> Face? {
        guard tab.kind == .pty, let face = faces[tab.surface], face.machine == machine() else { return nil }
        return face
    }

    /// The title kept look `face` shows: its chat's title now (`lane`, its run's: a title made after the switch too),
    /// else the one at the switch. An untitled chat's lane reads as its run's name, which is no title. `name`: the
    /// name the person gave the terminal's tab, which wins as on every tab.
    public static func title(of face: Face, lane: AgentActivityLane?, named name: String? = nil) -> String {
        if let name, !name.isEmpty { return name }
        return lane.flatMap { $0.title.isEmpty || $0.title == $0.name ? nil : $0.title } ?? face.title
    }

    /// The look of chat item `shown` on the terminal that runs its conversation `run`: the chat's title, with the terminal
    /// agent's mark (the chat's own icon for a harness with no brand).
    public static func terminalFace(_ shown: CmuxNextTabs.TabItem, harness: String?, machine: String, run: String) -> Face {
        let mark = harness.flatMap { AgentBrandCatalog.brand(for: $0) }.map { TabIcon.terminalAgentMark($0.rawValue) }
        return Face(title: shown.title, icon: mark ?? shown.icon, machine: machine, run: run)
    }

    /// Whether the terminal on `surface` keeps a look.
    public func keepsFace(_ surface: SurfaceID) -> Bool { faces[surface] != nil }

    /// The terminal on `surface` reads as `face` until ``dropFace(_:)``; nil keeps nothing.
    public func keep(_ face: Face?, on surface: SurfaceID) {
        if let face { wear(face, on: surface) }
    }

    /// The terminal on `surface` reads as itself again.
    public func dropFace(_ surface: SurfaceID) { wear(nil, on: surface) }

    /// The look the terminal on `surface` keeps now, and that look again (none: as itself): a switch that changes it
    /// and is refused puts back what was there (the hand-off's, whose agent still runs the conversation).
    public func look(on surface: SurfaceID) -> Face? { faces[surface] }
    public func put(back face: Face?, on surface: SurfaceID) { wear(face, on: surface) }

    /// The terminal on `surface` no longer reads as chat `run` (its hand-off's look). A look kept since for another
    /// reason stays: the chat takes the conversation back, and the terminal reads as it did until its tab closes.
    public func dropFace(_ surface: SurfaceID, of run: String) {
        if faces[surface]?.run == run { wear(nil, on: surface) }
    }

    /// No terminal reads as chat `run` any more: a hand-off that failed after its terminal was made (the daemon made
    /// the tab and refused the typed line) left the chat's look on a new shell.
    public func dropFaces(of run: String) {
        for surface in surfaces(wearing: run) { wear(nil, on: surface) }
    }

    /// Whether terminal `tab` keeps the look it had when its chat took the conversation back (no chat's own): nothing
    /// of its cell changes until it closes, also not its unread mark (its agent ends then, which marks a terminal).
    public func freezes(_ tab: TabModel, machine: @autoclosure () -> String?) -> Bool {
        face(of: tab, machine: machine()).map { $0.run == nil } ?? false
    }

    /// A frozen terminal's cell without the marks its agent's end gives it (unread, and the finished or failed mark:
    /// measured, the finished dot showed for 3 to 11 frames before the chat's tab took the cell).
    public static func unmarked(_ item: CmuxNextTabs.TabItem) -> CmuxNextTabs.TabItem {
        var item = item
        (item.isUnread, item.status, item.blockedKind, item.statusDetail) = (false, .none, nil, nil)
        return item
    }

    /// The line the hand-off's terminal runs: this app's acpmux, on this app's daemon, resuming chat `run` here.
    /// `stopsWork`: it does not wait for the agent's background work (`acpmux resume-here --stop-background`).
    /// `clear` first: the terminal is the hand-off's own (opened for it, or the one its last hand-off opened), and the
    /// typed line (long, and in a new terminal shown twice: typed ahead of the shell, then at its prompt) must not
    /// stay above the conversation.
    public static func resumeHere(_ acpmux: AcpmuxEnvironment, run: String, stopsWork: Bool = false) -> String {
        let quote = AgentResume.shellQuoted
        let env = ["ACPMUX_HOME": acpmux.home.path, "ACPMUX_SOCKET": acpmux.socketPath].map { "\($0.key)=\(quote($0.value))" }.sorted()
        // The screen and its scrollback start clean: the typed line says nothing to the person, also when they scroll up.
        return "clear; printf '\\033[3J'; " + (env + [quote(acpmux.executable.path), "resume-here", quote(run)] + (stopsWork ? ["--stop-background"] : [])).joined(separator: " ")
    }
}
