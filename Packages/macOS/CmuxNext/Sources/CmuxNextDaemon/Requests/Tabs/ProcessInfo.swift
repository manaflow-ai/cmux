import Foundation

/// `process-info {surface}`: the PTY's child and its foreground process, used to ask before closing a workspace whose
/// terminals run something. The request is generated (swift_app/bindings.json); its reply and the inits are here.
extension TerminalProcessInfoRequest {
    public struct Response: Decodable, Sendable, Equatable {
        public var pid: Int?
        /// The spawn command (`argv` joined), nil for the login shell.
        public var command: String?
        public var foregroundExecutable: String?
        /// The process that leads the terminal's foreground job (`foregroundExecutable`'s own): an agent that
        /// runs there, which Switch to Chat names to acpmux when the chat takes its conversation over.
        public var foregroundPid: Int?
        /// The tab's shell waits to start, so nothing runs in it: only in an answer to `start` false.
        public var parked: Bool?

        public init(pid: Int? = nil, command: String? = nil, foregroundExecutable: String? = nil, foregroundPid: Int? = nil, parked: Bool? = nil) {
            self.pid = pid
            self.command = command
            self.foregroundExecutable = foregroundExecutable
            self.foregroundPid = foregroundPid
            self.parked = parked
        }

        enum CodingKeys: String, CodingKey {
            case pid, command, parked
            case foregroundExecutable = "foreground_executable"
            case foregroundPid = "foreground_pid"
        }

        /// The foreground program when it is not the terminal's own shell
        /// (an editor, a build, an agent), else nil.
        public var runningProgram: String? {
            guard let executable = foregroundExecutable.map(Self.programName), !executable.isEmpty else { return nil }
            if Self.shells.contains(executable) { return nil }
            if let command, let spawned = command.split(separator: " ").first.map({ Self.basename(String($0)) }),
               spawned == executable, Self.shells.contains(spawned) { return nil }
            return executable
        }

        /// The program a tab close asks about: ``runningProgram``, except in a background task's terminal
        /// (`acpmux process show --follow`, AgentPaneProcessViewer). That tab only shows the task: closing it ends the
        /// view and the task keeps running, so it closes as an idle terminal does. A workspace or window close still
        /// asks (an incognito one deletes the chat, and its tasks stop).
        ///
        /// Nor in a Cloud v2 machine's terminal (``isCloudMachineTerminal``): the program in front is the machine's
        /// shell seen from here, and the tab asked "Still running: cmux-cloud-v2-bridge" at every close.
        public var programATabCloseAsksAbout: String? { isBackgroundTaskViewer || isCloudMachineTerminal ? nil : runningProgram }

        /// Whether the terminal was started on the Cloud v2 bridge's `term` (a machine's shell, cloud-ts/apps/cmux-bridge
        /// `terminalArgv`) and that program still leads its foreground. What runs in the machine's shell is not known
        /// here, so the tab closes as an idle shell does.
        public var isCloudMachineTerminal: Bool {
            guard let command, let executable = foregroundExecutable.map(Self.basename), executable == Self.cloudBridgeProgram else { return false }
            return command.split(separator: " ").contains { Self.basename(String($0)) == Self.cloudBridgeProgram } && command.contains(" term")
        }

        /// Whether the terminal was spawned as a background task's viewer (on this Mac, or the `/bin/sh -c` one on a
        /// chat's machine) and the viewer still runs in its foreground. The viewer's words as arguments of another
        /// program (an editor, `cmux remote exec`) do not count.
        public var isBackgroundTaskViewer: Bool {
            guard let command, let executable = foregroundExecutable.map(Self.basename),
                  Self.backgroundTaskViewerPrograms.contains(executable),
                  let arguments = command.range(of: Self.backgroundTaskViewerArguments) else { return false }
            let head = command.prefix(upTo: arguments.lowerBound)
            return Self.backgroundTaskViewerPrograms.contains(Self.basename(String(head)))
                || command.hasPrefix("/bin/sh -c ") && head.hasSuffix(#" exec "$b" acp"#)
        }

        /// What both viewers' spawn commands hold right after the program (AgentPaneProcessViewer's argv, joined).
        static let backgroundTaskViewerArguments = " process show --follow --session "
        /// The programs a viewer runs as: acpmux, or the cmux binary that serves it (`cmux-tui` on a Cloud machine).
        static let backgroundTaskViewerPrograms: Set<String> = ["acpmux", "cmux", "cmux-tui"]

        /// The Cloud v2 bridge's program (cloud-ts/apps/cmux-bridge, bundled in the app's `Resources/bin`).
        static let cloudBridgeProgram = "cmux-cloud-v2-bridge"

        /// Interactive shells a terminal idles in.
        static let shells: Set<String> = ["zsh", "bash", "fish", "sh", "dash", "ksh", "tcsh", "csh", "nu", "xonsh", "elvish", "pwsh", "login"]

        /// The program's name for a person: the executable's file name, except for a tool installed as one file per
        /// version (Claude Code runs `~/.local/share/claude/versions/2.1.323`), which is named by the folder that holds
        /// its versions ("claude"), never by its version number ("Still running: 2.1.323.").
        static func programName(_ path: String) -> String {
            let name = basename(path)
            guard isVersion(name) else { return name }
            var folders = (path as NSString).pathComponents.dropLast()
            while let last = folders.last, last == "versions" || isVersion(last) { folders.removeLast() }
            guard let tool = folders.last, tool != "/", !tool.isEmpty else { return name }
            return tool.hasPrefix(".") ? String(tool.dropFirst()) : tool
        }

        /// A version number as a file or folder name: `2.1.323`, `v1.4`, `20.11.0`.
        static func isVersion(_ name: String) -> Bool {
            let digits = name.hasPrefix("v") ? name.dropFirst() : Substring(name)
            let parts = digits.split(separator: ".", omittingEmptySubsequences: false)
            return parts.count >= 2 && parts.allSatisfy { !$0.isEmpty && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }
        }

        static func basename(_ path: String) -> String {
            var name = (path as NSString).lastPathComponent
            if name.hasPrefix("-") { name.removeFirst() }  // login shells: `-zsh`
            return name
        }
    }

    /// A read of `surface`'s process that the person did not ask for: nil for a stand-in tab (a Ctrl-` or split still
    /// opening), whose terminal has no process in the daemon yet, so the read is never sent and never shows "This pane is
    /// still opening". The boundary's own test (`DaemonRequestExecutor.standInReference`), so the two never disagree.
    public init?(reading surface: SurfaceID) {
        guard surface.rawValue < ProvisionalPane.firstHandle else { return nil }
        self.surface = surface
    }
}
