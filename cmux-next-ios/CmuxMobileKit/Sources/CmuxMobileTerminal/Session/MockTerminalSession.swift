// In every build: DEBUG mock mode and the App Review demo account (server-flagged,
// AppStore.loadReviewDemo) use it. A live account never does (TerminalSessionChoice).
import CmuxMobileTransport
import Foundation

/// A terminal that needs no Mac: a tiny shell with a line editor, scripted
/// output (ls, git log, a long build log for scrolling) and two alternate
/// screen programs (`htop`, `vim`). It plays the owner's role: it receives the
/// bytes Ghostty encodes for keys and writes VT output back.
@MainActor
public final class MockTerminalSession: TerminalSession {
    public private(set) var programName = "zsh"
    public private(set) var isAlternateScreen = false

    private var handler: (@MainActor (TerminalSessionEvent) -> Void)?
    private let clock: any Clock<Duration>
    private let playsIntro: Bool
    /// The intro is written at once (the review demo): the terminal opens on its
    /// last commands and takes typing from the first frame. Off: it is typed out.
    private let instantIntro: Bool
    /// Pauses are skipped while the instant intro is written.
    private var paced = true
    private var columns = 50
    private var rows = 40
    private var line = ""
    private var program: Program = .shell
    private var tasks: [Task<Void, Never>] = []
    private var busy = false
    private var escapeBuffer: [UInt8] = []
    private var history: [String] = []
    /// The shell's working folder (`cd`, `pwd`, the prompt), from the repository it opens in.
    private var directory = MockOutput.repository
    /// The folder before the last `cd` (`cd -`).
    private var previousDirectory = MockOutput.repository
    /// The emulated round trip: each write of input reaches the shell this
    /// much later, in order (`-cmux-mobile-term-rtt-ms N`; predictive echo
    /// dogfood and measurement). Zero answers at once.
    private let roundTrip: Duration
    private var inFlight: [(due: ContinuousClock.Instant, bytes: Data)] = []
    private var delivery: Task<Void, Never>?
    /// Plays the Mac's side of a resize (`-CmuxMobileTerminalDemoMac`): the
    /// grid answers a round trip later with the Mac's `resized` (a
    /// `.hostGrid`), a mirror reset (`ESC c`) and one replay of the whole
    /// screen, the way `DaemonTerminalSession` delivers it. Nil: the mock
    /// resizes in place, as a local shell does.
    private let macResize: Duration?
    /// The grid the "Mac" answered last (nil before the first resize).
    private var macGrid: (columns: Int, rows: Int)?
    /// Everything written on the primary screen, for the Mac's replay.
    private var transcript: [String] = []
    private var transcriptBytes = 0
    private var resizeAnswer: Task<Void, Never>?
    private var answers: [(due: ContinuousClock.Instant, columns: Int, rows: Int)] = []
    /// `historywindow`: the older rows the "Mac" holds back until the reader
    /// scrolls near the top of the rows shown, the rows shown, and how long
    /// the older rows' replay takes to come.
    private var heldBack: (older: [String], shown: [String], delay: Int)?
    /// `claude --stream`: the agent's transcript scrolls under its header
    /// while it works (a line every 120 ms through a scroll region, as
    /// Claude Code redraws), the input box and header untouched.
    private var agentLines = 0
    /// DEBUG bench: the older-row fetches taken (`loadOlderHistory`).
    public private(set) var historyFetches = 0
    /// `claude --real`: the agent screen scrolls as a whole, as Claude Code's
    /// does (no fixed header: its welcome box scrolls away with the
    /// transcript); only the input box and the footer stay on the last rows.
    private var agentScrolls = false
    /// Row codes (`-CmuxMobileTerminalDemoRowCodes`): a full-screen program's
    /// rows end in two cells whose colors give the row's number
    /// (`rowCode`), so a frame shows which rows of the grid it shows; the
    /// continuity check reads them (tools/ios-terminal-row-codes.py).
    private let rowCodes: Bool

    private enum Program {
        case shell
        case htop(tick: Int)
        case vim(MockVim)
        /// A full-screen agent like Claude Code: a header box on its first
        /// rows, the transcript, and its input box on the last rows with the
        /// cursor in it.
        case agent
    }

    /// `playsIntro`: run `ls -la`, `git log` and a build when the session starts.
    public init(clock: any Clock<Duration> = ContinuousClock(), playsIntro: Bool = true, instantIntro: Bool = false,
                roundTrip: Duration = .zero, macResize: Duration? = nil, rowCodes: Bool = false) {
        self.rowCodes = rowCodes
        self.clock = clock
        self.playsIntro = playsIntro
        self.instantIntro = instantIntro
        self.roundTrip = roundTrip
        self.macResize = macResize
    }

    /// `CMUX_MOBILE_TABS_STRESS_STREAM=MS` (DEBUG and Demo mock data): every mock shell prints a
    /// row every MS milliseconds from its start (the tab grid's stress bench, TabZoomStressUITests).
    #if DEBUG
    nonisolated static let stressStreamMS: Int? = ProcessInfo.processInfo.environment["CMUX_MOBILE_TABS_STRESS_STREAM"]
        .flatMap(Int.init).flatMap { $0 > 0 ? $0 : nil }
    #else
    nonisolated static let stressStreamMS: Int? = nil
    #endif

    public var remoteRows: Int? { macGrid?.rows }
    public var remoteColumns: Int? { macGrid?.columns }

    public func start(_ handler: @escaping @MainActor (TerminalSessionEvent) -> Void) {
        self.handler = handler
        handler(.title("zsh — cmux-next"))
        let intro = playsIntro
        if instantIntro { paced = false }
        let streamMS = Self.stressStreamMS
        run { session in
            defer { session.paced = true }
            session.write("Last login: Mon Oct 12 09:41:07 on ttys004\r\n")
            session.prompt()
            if let streamMS {
                // The tab grid's stress bench: the shell prints a row every `streamMS` for as long
                // as the session runs.
                session.write("stream 1000000 \(streamMS)\r\n")
                try await session.execute("stream 1000000 \(streamMS)")
                return
            }
            guard intro else { return }
            var commands = ["ls -la", "git log --oneline --graph -n 18", "cargo build --release -p cmux-mobile-host"]
            #if DEBUG
            // Setup's intro pictures (`DemoTour`, which this module doesn't import): the listing and the history
            // don't both fit a display under 1000 points tall, and the first rows would sit cut under the bar.
            if let height = ProcessInfo.processInfo.environment["CMUX_MOBILE_DEMO_TOUR"].flatMap(Double.init),
               height < 1000 { commands.removeFirst() }
            #endif
            for command in commands {
                try await session.typeCommand(command)
            }
        }
    }

    public func send(_ bytes: Data) {
        guard roundTrip > .zero else { return deliver(bytes) }
        inFlight.append((ContinuousClock.now + roundTrip, bytes))
        guard delivery == nil else { return }
        delivery = Task { [weak self] in
            while let self, let next = self.inFlight.first {
                try? await Task.sleep(until: next.due, clock: .continuous)
                guard !Task.isCancelled else { return }
                self.inFlight.removeFirst()
                self.deliver(next.bytes)
            }
            self?.delivery = nil
        }
    }

    private func deliver(_ bytes: Data) {
        for byte in bytes { receive(byte) }
        // A lone ESC at the end of a write is the Escape key, not a sequence start.
        if escapeBuffer == [0x1B] {
            escapeBuffer.removeAll()
            handle(.escape)
        }
    }

    public func resize(columns: Int, rows: Int) {
        if let macResize {
            answerResize(columns: columns, rows: rows, after: macResize)
            return
        }
        guard columns > 0, rows > 0, columns != self.columns || rows != self.rows else { return }
        self.columns = columns
        self.rows = rows
        switch program {
        case .shell: break
        case .htop(let tick): drawHtop(tick: tick)
        case .vim(var vim):
            write(vim.render(columns: columns, rows: rows))
            program = .vim(vim)
        case .agent: drawAgent()
        }
    }

    /// The Mac's answer to a resize: its grid, a mirror reset and one replay
    /// (the primary screen's history, then the program's screen at the new
    /// size), in one turn of the main queue like a `resized` event line.
    /// Every resize is answered, in order, as the daemon does (two toggles
    /// inside a round trip get two answers).
    private func answerResize(columns: Int, rows: Int, after delay: Duration) {
        guard columns > 0, rows > 0 else { return }
        answers.append((ContinuousClock.now + delay, columns, rows))
        guard resizeAnswer == nil else { return }
        let clock = ContinuousClock()
        resizeAnswer = Task { [weak self] in
            while let self, let next = self.answers.first {
                try? await clock.sleep(until: next.due)
                guard !Task.isCancelled else { return }
                self.answers.removeFirst()
                self.answer(columns: next.columns, rows: next.rows)
            }
            self?.resizeAnswer = nil
        }
    }

    /// The mouse reporting htop turns on (and the Mac's replay keeps).
    static let htopMouse = "\u{1B}[?1000h\u{1B}[?1006h"

    private func answer(columns: Int, rows: Int) {
        if let grid = macGrid, grid.columns == columns, grid.rows == rows { return }
        self.columns = columns
        self.rows = rows
        macGrid = (columns, rows)
        handler?(.hostGrid(columns: columns, rows: rows))
        handler?(.output(Data("\u{1B}c".utf8)))
        var replay = transcript.joined()
        switch program {
        case .shell: break
        case .htop(let tick):
            replay += "\u{1B}[?1049h\u{1B}[H\u{1B}[2J" + Self.htopMouse + MockHtop.render(columns: columns, rows: rows, tick: tick)
        case .vim(var vim):
            replay += "\u{1B}[?1049h\u{1B}[H\u{1B}[2J" + vim.render(columns: columns, rows: rows)
            program = .vim(vim)
        case .agent:
            replay += "\u{1B}[?1049h" + agentScreen()
        }
        if isAlternateScreen { replay += codeStamp() }
        handler?(.output(Data(replay.utf8)))
    }

    /// `historywindow`'s older rows: the Mac's reset and replay, `delay` ms
    /// after the ask, like `DaemonTerminalSession.loadOlderHistory()`.
    @discardableResult
    public func loadOlderHistory() -> Bool {
        guard let held = heldBack else { return false }
        heldBack = nil
        historyFetches += 1
        let task = Task { [weak self] in
            try? await self?.pause(held.delay)
            guard let self, !Task.isCancelled else { return }
            self.handler?(.output(TerminalReclaimHold.reset))
            self.handler?(.output(Data((held.older + held.shown).map { $0 + "\r\n" }.joined().utf8)))
            self.prompt()
        }
        tasks.append(task)
        return true
    }

    public func stop() {
        resizeAnswer?.cancel()
        resizeAnswer = nil
        answers.removeAll()
        for task in tasks { task.cancel() }
        tasks.removeAll()
        delivery?.cancel()
        delivery = nil
        inFlight.removeAll()
        handler = nil
    }

    /// The `links` command's rows, at `columns` (row 3 is broken at that edge).
    nonisolated static func linkFixtures(columns: Int) -> String {
        let broken = "3 broken  ⎿ "
        let long = "https://example.com/claude/broke/this/link/at/the/edge?step=3"
        let split = max(8, min(long.count - 4, columns - broken.count))
        return [
            "\u{1B}[1mlinks\u{1B}[0m: select any part of one",
            "1 plain   https://cmux.com/docs/ios (docs)",
            "2 wrapped https://github.com/manaflow-ai/cmux/pull/71234/files?diff=split&w=1#diff-terminal-links-selection-open-link-menu",
            broken + long.prefix(split),
            "  " + long.dropFirst(split),
            "4 osc8    \u{1B}]8;;https://cmux.com/blog/terminal-links\u{1B}\\\u{1B}[4mcmux blog: terminal links\u{1B}[24m\u{1B}]8;;\u{1B}\\",
            "5 local   ➜ Local: localhost:5173/",
            "6 file    /Users/me/App.swift:12: warn",
            "7 punct   (see https://cmux.com/blog).",
            "8 prose   nothing to open here",
            "9 two     https://a.test and https://b.test",
        ].joined(separator: "\r\n") + "\r\n" + codexWrappedPath(columns: columns) + homePaths
    }

    /// Rows 11 and 12: paths under the Mac's home folder as Claude Code prints them (T124), one
    /// after a label and one on a row of its own under a short row, ending a sentence. A blank
    /// row first: row 10's path ends at the edge, and a number on the next row reads as its tail.
    nonisolated static let homePaths = [
        "",
        "11 home   Report: ~/Development/reports/agent-triple-logo.html",
        "12 near   material moved to",
        "  ~/Development/reports/agent-triple-logo-mac-dropped/.",
    ].joined(separator: "\r\n") + "\r\n"

    /// Row 10: a path in Codex's plain reply, wrapped the way its word wrapper does it: after
    /// a `/` where the next piece (`Development/`) does not fit, 8 cells short of the right
    /// edge, the rest under the text with a hanging indent (greedy, after `/` or `-`).
    nonisolated static func codexWrappedPath(columns: Int) -> String {
        let head = "• HTML proof (/Users/example/"
        let pad = max(1, columns - 8 - "10 codex".count - head.count)
        var rows = ["10 codex" + String(repeating: " ", count: pad) + head]
        var pieces: [String] = [], piece = ""
        for character in "Development/cmux-v2-record-club/world/proof.html)" {
            piece.append(character)
            if character == "/" || character == "-" { pieces.append(piece); piece = "" }
        }
        pieces.append(piece)
        rows.append("    ")
        let width = max(columns, 24)
        for piece in pieces {
            if rows[rows.count - 1].count + piece.count > width, rows[rows.count - 1].count > 4 { rows.append("    ") }
            rows[rows.count - 1] += piece
        }
        return rows.joined(separator: "\r\n") + "\r\n"
    }

    // MARK: Output

    private func write(_ text: String) {
        if macResize != nil, !isAlternateScreen { record(text) }
        let data = Data((isAlternateScreen ? text + codeStamp() : text).utf8)
        #if DEBUG
        // No link in mock mode: the shell's output is what the transport would deliver.
        ReceivedByteCount.shared.add(data.count)
        #endif
        handler?(.output(data))
    }

    /// The primary screen's history the Mac would replay (its last 256 KB).
    private func record(_ text: String) {
        transcript.append(text)
        transcriptBytes += text.utf8.count
        while transcriptBytes > 256 << 10, transcript.count > 1 {
            transcriptBytes -= transcript.removeFirst().utf8.count
        }
    }

    private func setAlternate(_ on: Bool, program name: String) {
        isAlternateScreen = on
        programName = name
        // Not part of the primary screen's history (the Mac's replay).
        handler?(.output(Data((on ? "\u{1B}[?1049h\u{1B}[H\u{1B}[2J" : "\u{1B}[?1049l").utf8)))
        handler?(.alternateScreen(on))
        handler?(.title(on ? "\(name) — cmux-next" : "zsh — cmux-next"))
    }

    private func prompt() {
        // The branch and its changes only inside the repository, as the prompt shows them on a Mac.
        let branch = MockOutput.isInRepository(directory) ? " on \u{1B}[35m\u{E0A0} main\u{1B}[0m \u{1B}[2m[!2 ?1]\u{1B}[0m" : ""
        write("\r\n\u{1B}[36m\(MockOutput.displayPath(directory))\u{1B}[0m\(branch)\r\n\u{1B}[32m❯\u{1B}[0m ")
    }

    private func run(_ body: @escaping @MainActor (MockTerminalSession) async throws -> Void) {
        busy = true
        let task = Task { [weak self] in
            guard let self else { return }
            try? await body(self)
            self.busy = false
        }
        tasks.append(task)
    }

    private func pause(_ milliseconds: Int) async throws {
        guard paced else { return }
        try await clock.sleep(for: .milliseconds(milliseconds))
    }

    /// Types `command` at the prompt like a person, then runs it.
    private func typeCommand(_ command: String) async throws {
        try await pause(500)
        for character in command {
            write(String(character))
            try await pause(Int.random(in: 25...70))
        }
        try await pause(250)
        write("\r\n")
        try await execute(command)
    }

    // MARK: Input

    private func receive(_ byte: UInt8) {
        if !escapeBuffer.isEmpty || byte == 0x1B {
            escapeBuffer.append(byte)
            if let key = MockKey.parse(escapeBuffer) {
                escapeBuffer.removeAll()
                handle(key)
            } else if escapeBuffer.count > 8 {
                escapeBuffer.removeAll()
            }
            return
        }
        handle(MockKey(byte: byte))
    }

    private func handle(_ key: MockKey) {
        switch program {
        case .shell: shellKey(key)
        case .htop: if key == .char("q") || key == .control("c") || key == .f10 { exitProgram() }
        case .vim(var vim):
            if vim.handle(key) == .quit {
                exitProgram()
            } else {
                write(vim.render(columns: columns, rows: rows))
                program = .vim(vim)
            }
        case .agent: if key == .control("c") || key == .escape { exitProgram() }
        }
    }

    private func shellKey(_ key: MockKey) {
        guard !busy else {
            if key == .control("c") { cancelRunning() }
            return
        }
        switch key {
        case .enter:
            let command = line.trimmingCharacters(in: .whitespaces)
            line = ""
            write("\r\n")
            if !command.isEmpty { history.append(command) }
            run { try await $0.execute(command) }
        case .backspace:
            guard !line.isEmpty else { return }
            line.removeLast()
            write("\u{8} \u{8}")
        case .control("c"):
            line = ""
            write("^C")
            prompt()
        case .control("l"):
            write("\u{1B}[H\u{1B}[2J")
            write("\u{1B}[32m❯\u{1B}[0m \(line)")
        case .control("d"):
            if line.isEmpty { write("\r\n\u{1B}[2mexit is disabled in this session\u{1B}[0m"); prompt() }
        case .up:
            guard let last = history.last else { return }
            write(String(repeating: "\u{8} \u{8}", count: line.count))
            line = last
            write(last)
        case .char(let character):
            line.append(character)
            write(String(character))
        case .text(let text):
            line += text
            write(text)
        default:
            break
        }
    }

    private func cancelRunning() {
        tasks.last?.cancel()
        busy = false
        write("^C")
        prompt()
    }

    private func exitProgram() {
        for task in tasks { task.cancel() }
        tasks.removeAll()
        program = .shell
        setAlternate(false, program: "zsh")
        busy = false
        prompt()
    }

    // MARK: Commands

    private func execute(_ command: String) async throws {
        let parts = command.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard let name = parts.first else { return prompt() }
        let arguments = Array(parts.dropFirst())
        let flags = arguments.filter { $0.hasPrefix("-") && $0.count > 1 }
        switch name {
        case "ls":
            let target = arguments.first { !$0.hasPrefix("-") }
            try await stream(MockOutput.ls(target, in: directory, long: flags.contains { $0.contains("l") }))
        case "cd":
            if arguments.first == "-" {
                (directory, previousDirectory) = (previousDirectory, directory)
                write(MockOutput.displayPath(directory) + "\r\n")
            } else {
                let moved = MockOutput.cd(arguments.first, from: directory)
                if let error = moved.error {
                    write(error + "\r\n")
                } else if moved.directory != directory {
                    previousDirectory = directory
                    directory = moved.directory
                }
            }
        case "pwd": write(directory + "\r\n")
        case "whoami": write(MockOutput.user + "\r\n")
        case "hostname": write(MockOutput.hostName + "\r\n")
        case "uname": try await stream(MockOutput.uname(flags))
        case "date": write(MockOutput.date(utc: flags.contains("-u")) + "\r\n")
        case "git" where !MockOutput.isInRepository(directory):
            write("fatal: not a git repository (or any of the parent directories): .git\r\n")
        case "git":
            try await git(arguments)
        case "cargo", "make", "build": try await stream(MockOutput.buildLog(), lineDelay: 4, batch: 3)
        case "stream":
            // stream [LINES=3000] [MS=20]: numbered rows like the rig's stream20.py,
            // for timing a drag while output streams (termqa G-04).
            let count = parts.count > 1 ? Int(parts[1]) ?? 3000 : 3000
            let delay = parts.count > 2 ? Int(parts[2]) ?? 20 : 20
            // Each row is made as it is written: `stream 1000000 20` held a
            // million rows (about 90 MB) in memory for as long as it ran.
            let lines = (1...max(1, count)).lazy.map { String(format: "#%07d \u{1B}[3%dmstreamed row\u{1B}[0m %@", $0, 1 + $0 % 6, String(repeating: "x", count: $0 % 30)) }
            try await stream(lines, lineDelay: delay)
        case "codex":
            // An inline TUI like Codex CLI's fresh session (termqa D1): a short
            // document whose cursor sits in an input box with rows below it.
            // `codex N`: N rows of an earlier answer above the box.
            let rule = String(repeating: "-", count: max(10, min(40, columns - 2)))
            let earlier = (0..<(parts.count > 1 ? Int(parts[1]) ?? 0 : 0)).map { "• earlier answer row \($0 + 1)\r\n" }.joined()
            write("\u{1B}[H\u{1B}[2J\u{1B}[3J" + earlier + "╭\(rule)╮\r\n│ >_ OpenAI Codex\r\n│ model: gpt-6 high   /model to change\r\n│ directory: ~/cmux-next\r\n╰\(rule)╯\r\n\r\n"
                + "  To get started, describe a task or try one of these commands:\r\n\r\n  /init - create an AGENTS.md file\r\n  /status - show current session configuration\r\n\r\n"
                + "› Ask Codex to do anything\r\n\r\n  ? for shortcuts                          100% context left")
            write("\u{1B}[2A\r\u{1B}[2C")
            return
        case "historywindow":
            // historywindow [SHOWN=150] [OLDER=2000] [MS=60]: a Mac terminal
            // attached with its latest rows first (DaemonTerminalSession): SHOWN
            // rows now, and OLDER more once the reader scrolls near the top,
            // MS ms later, as the Mac delivers them: a mirror reset (ESC c)
            // and one replay of the whole window.
            let shown = max(1, parts.count > 1 ? Int(parts[1]) ?? 150 : 150)
            let older = max(1, parts.count > 2 ? Int(parts[2]) ?? 2000 : 2000)
            let delay = max(0, parts.count > 3 ? Int(parts[3]) ?? 60 : 60)
            func row(_ index: Int) -> String { "history row \(index) " + String(repeating: "lorem ", count: 1 + index % 7) }
            let rows = (older + 1...older + shown).map(row)
            heldBack = ((1...older).map(row), rows, delay)
            write(rows.map { $0 + "\r\n" }.joined())
        case "rowlines":
            // rowlines [N=200]: numbered shell rows ending in their row code
            // (mod 64), for the continuity check on the primary screen.
            let count = max(1, parts.count > 1 ? Int(parts[1]) ?? 200 : 200)
            let lines = (1...count).lazy.map { [columns] index in
                "shell row \(index)" + (columns > 2 ? "\u{1B}[\(columns - 1)G" + Self.rowCode(index) : "")
            }
            try await stream(lines, lineDelay: 2, batch: 20)
        case "links":
            // Link fixtures for the selection's Open Link (TerminalLinkDemo): a plain URL, one
            // the terminal wraps, one a program broke at the edge itself, an OSC 8 link, a dev
            // server, a file path, trailing punctuation, prose, two links on one row, a path
            // Codex's word wrapper broke short of the edge and paths under the home folder.
            write(Self.linkFixtures(columns: columns))
        case "clear": write("\u{1B}[H\u{1B}[2J")
        case "echo": write(MockOutput.expand(arguments.joined(separator: " "), directory: directory) + "\r\n")
        case "cat": try await stream(MockOutput.file(named: parts.dropFirst().first ?? ""))
        case "help": try await stream(MockOutput.help)
        case "htop", "top":
            busy = false
            program = .htop(tick: 0)
            setAlternate(true, program: "htop")
            // htop reports the mouse (button events, SGR coordinates).
            handler?(.output(Data(Self.htopMouse.utf8)))
            startHtopTicker()
            return
        case "claude":
            busy = false
            program = .agent
            agentLines = 0
            agentScrolls = parts.contains("--real")
            setAlternate(true, program: "claude")
            drawAgent()
            if parts.contains("--stream") { startAgentStream() }
            return
        case "vim", "vi", "nvim":
            busy = false
            let file = parts.dropFirst().first ?? "README.md"
            var vim = MockVim(file: file, lines: MockOutput.fileLines(named: file))
            setAlternate(true, program: "vim")
            write(vim.render(columns: columns, rows: rows))
            program = .vim(vim)
            return
        default:
            write("zsh: command not found: \(name)\r\n")
        }
        prompt()
    }

    /// `git` in the repository: the subcommands a reviewer is likely to try.
    private func git(_ arguments: [String]) async throws {
        guard let subcommand = arguments.first else {
            return write("usage: git [--version] [--help] <command> [<args>]\r\n")
        }
        switch subcommand {
        case "log": try await stream(MockOutput.gitLog)
        case "status": try await stream(MockOutput.gitStatus)
        case "branch": try await stream(MockOutput.gitBranch)
        case "diff": try await stream(arguments.contains("--stat") ? MockOutput.gitDiffStat : MockOutput.gitDiff)
        case "pull": write("Already up to date.\r\n")
        case "fetch": break
        case "--version", "version": write("git version 2.50.1 (Apple Git-155)\r\n")
        default: write("git: '\(subcommand)' is not a git command. See 'git --help'.\r\n")
        }
    }

    /// Writes `lines` `batch` at a time, `lineDelay` ms apart. Takes them as
    /// they come, so a long lazy stream is never held whole.
    private func stream<Lines: Sequence<String>>(_ lines: Lines, lineDelay: Int = 12, batch: Int = 1) async throws {
        var chunk: [String] = []
        for line in lines {
            chunk.append(line)
            guard chunk.count >= batch else { continue }
            write(chunk.map { $0 + "\r\n" }.joined())
            chunk.removeAll(keepingCapacity: true)
            try await pause(lineDelay)
        }
        guard !chunk.isEmpty else { return }
        write(chunk.map { $0 + "\r\n" }.joined())
        try await pause(lineDelay)
    }

    // MARK: htop

    /// The agent program's screen at the current grid: its header box on
    /// rows 1-3, transcript rows, and the input box on the last three rows
    /// with the cursor after its prompt.
    private func drawAgent() { write(agentScreen()) }

    /// The agent screen's bytes at the current grid.
    private func agentScreen() -> String {
        if agentScrolls { return scrollingAgentScreen() }
        let rule = String(repeating: "\u{2500}", count: max(10, min(60, columns - 2)))
        var out = "\u{1B}[H\u{1B}[2J"
        out += "\u{1B}[1;1H\u{256D}\(rule)\u{256E}"
        out += "\u{1B}[2;1H\u{2502} \u{1B}[33m\u{273B}\u{1B}[0m Claude Code (mock)  ~/cmux-next"
        out += "\u{1B}[3;1H\u{2570}\(rule)\u{256F}"
        let last = max(4, rows - 3)
        if last >= 5 {
            for row in 5...last {
                out += "\u{1B}[\(row);1H" + (row % 4 == 1 ? "\u{1B}[32m\u{23FA}\u{1B}[0m answer \(row - 4)" : "  transcript row \(row - 4)")
            }
        }
        out += "\u{1B}[\(rows - 2);1H\u{256D}\(rule)\u{256E}"
        out += "\u{1B}[\(rows - 1);1H\u{2502} > "
        out += "\u{1B}[\(rows);1H\u{2570}\(rule)\u{256F}"
        out += "\u{1B}[\(rows - 1);5H"
        return out
    }

    /// `claude --real`'s screen: the transcript's last rows above the input
    /// box (3 rows) and the footer, all redrawn at once as Claude Code does.
    private func scrollingAgentScreen() -> String {
        let rule = String(repeating: "\u{2500}", count: max(10, min(60, columns - 2)))
        let lines = Self.agentTranscript(width: columns - 2, streamed: agentLines)
        let area = max(1, rows - 4)
        var out = "\u{1B}[H\u{1B}[2J"
        for (index, text) in lines.suffix(area).enumerated() {
            out += "\u{1B}[\(index + 1 + max(0, area - lines.count));1H" + text
        }
        out += "\u{1B}[\(rows - 3);1H\u{1B}[2m\u{256D}\(rule)\u{256E}\u{1B}[0m"
        out += "\u{1B}[\(rows - 2);1H\u{1B}[2m\u{2502}\u{1B}[0m > "
        out += "\u{1B}[\(rows - 1);1H\u{1B}[2m\u{2570}\(rule)\u{256F}\u{1B}[0m"
        out += "\u{1B}[\(rows);1H  \u{1B}[2m? for shortcuts\u{1B}[0m"
        out += "\u{1B}[\(rows - 2);5H"
        return out
    }

    /// The scrolling agent's transcript: its welcome box (which scrolls away
    /// like any other row), a few turns, and `streamed` rows written since.
    nonisolated static func agentTranscript(width: Int, streamed: Int) -> [String] {
        let rule = String(repeating: "\u{2500}", count: max(10, min(58, width - 2)))
        var lines = [
            "\u{1B}[33m\u{256D}\(rule)\u{256E}\u{1B}[0m",
            "\u{1B}[33m\u{2502}\u{1B}[0m \u{1B}[33m\u{273B}\u{1B}[0m Welcome to Claude Code (mock)",
            "\u{1B}[33m\u{2502}\u{1B}[0m   cwd: ~/cmux-next",
            "\u{1B}[33m\u{2570}\(rule)\u{256F}\u{1B}[0m",
            "",
        ]
        for turn in 1...6 {
            lines.append("\u{1B}[2m>\u{1B}[0m fix the keyboard resize, part \(turn)")
            lines.append("")
            lines.append("\u{1B}[32m\u{23FA}\u{1B}[0m Reading the terminal's layout pass (\(turn))")
            for row in 1...4 { lines.append("  \u{23BF} TerminalViewController.swift:\(1000 + turn * 40 + row)") }
            lines.append("\u{1B}[32m\u{23FA}\u{1B}[0m The rows follow the stack; turn \(turn) done.")
            lines.append("")
        }
        for n in stride(from: 1, through: streamed, by: 1) {
            lines.append(n % 5 == 0 ? "\u{1B}[32m\u{23FA}\u{1B}[0m streamed answer \(n)" : "  \u{23BF} streamed row \(n)")
        }
        return lines
    }

    /// Two cells at the end of every row, colored by its number (mod 64):
    /// the high three bits from a red palette, the low three from a dark
    /// one, far enough apart to read from a compressed video frame. The
    /// cursor and its attributes are kept (DECSC/DECRC).
    private func codeStamp() -> String {
        guard rowCodes, columns > 2, rows > 0 else { return "" }
        var out = "\u{1B}7"
        for row in 1...rows { out += "\u{1B}[\(row);\(columns - 1)H" + Self.rowCode(row - 1) }
        return out + "\u{1B}8"
    }

    /// The two cells for row `index` (`codeStamp`).
    nonisolated static func rowCode(_ index: Int) -> String {
        let high = rowCodeHigh[(index / 8) % 8], low = rowCodeLow[index % 8]
        return "\u{1B}[48;2;\(high.0);\(high.1);\(high.2)m \u{1B}[48;2;\(low.0);\(low.1);\(low.2)m \u{1B}[0m"
    }

    nonisolated static let rowCodeHigh: [(Int, Int, Int)] = [(240, 32, 32), (240, 32, 144), (240, 32, 240), (240, 144, 32),
                                                 (240, 144, 144), (240, 144, 240), (240, 240, 32), (240, 240, 144)]
    nonisolated static let rowCodeLow: [(Int, Int, Int)] = [(32, 32, 144), (32, 32, 240), (32, 144, 32), (32, 144, 144),
                                                (32, 144, 240), (32, 240, 32), (32, 240, 144), (32, 240, 240)]

    /// One transcript line every 120 ms: the rows between the header (1-3)
    /// and the input box (the last 3) scroll up by one inside a scroll
    /// region, the new line is written on the region's last row, and the
    /// cursor goes back to the input box.
    private func startAgentStream() {
        let task = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, case .agent = self.program else { return }
                self.agentLines += 1
                if self.agentScrolls {
                    // Claude Code redraws its whole screen for a new line.
                    self.write(self.scrollingAgentScreen())
                    do { try await self.pause(120) } catch { return }
                    continue
                }
                let n = self.agentLines
                let bottom = max(5, self.rows - 4)
                let text = n % 5 == 0 ? "\u{1B}[32m\u{23FA}\u{1B}[0m streamed answer \(n): the agent is still working"
                    : "  \u{2514} streamed row \(n) \u{00B7} \(100 + n % 7) skills available"
                self.write("\u{1B}[4;\(bottom)r\u{1B}[\(bottom);1H\n\u{1B}[2K\(text)\u{1B}[r\u{1B}[\(self.rows - 1);5H")
                do { try await self.pause(120) } catch { return }
            }
        }
        tasks.append(task)
    }

    private func startHtopTicker() {
        let task = Task { [weak self] in
            var tick = 0
            while !Task.isCancelled {
                guard let self, case .htop = self.program else { return }
                self.drawHtop(tick: tick)
                self.program = .htop(tick: tick)
                tick += 1
                do { try await self.pause(900) } catch { return }
            }
        }
        tasks.append(task)
    }

    private func drawHtop(tick: Int) {
        write(MockHtop.render(columns: columns, rows: rows, tick: tick))
    }
}

/// One decoded input key (what Ghostty encoded for a key press).
enum MockKey: Equatable {
    case char(Character), text(String), control(Character)
    case enter, backspace, tab, escape, up, down, left, right, f10, other

    init(byte: UInt8) {
        switch byte {
        case 0x0D, 0x0A: self = .enter
        case 0x7F, 0x08: self = .backspace
        case 0x09: self = .tab
        case 0x01...0x1A: self = .control(Character(UnicodeScalar(byte + 0x60)))
        case 0x20...0x7E: self = .char(Character(UnicodeScalar(byte)))
        default: self = byte >= 0x80 ? .text(String(decoding: [byte], as: UTF8.self)) : .other
        }
    }

    /// A complete escape sequence, or nil while more bytes are needed.
    static func parse(_ bytes: [UInt8]) -> MockKey? {
        guard bytes.first == 0x1B else { return .other }
        if bytes.count == 1 { return nil }
        if bytes[1] != 0x5B, bytes[1] != 0x4F { return .escape }
        guard bytes.count >= 3, let last = bytes.last, (0x40...0x7E).contains(last) || bytes.count > 2 && bytes[1] == 0x4F else { return nil }
        switch last {
        case 0x41: return .up
        case 0x42: return .down
        case 0x43: return .right
        case 0x44: return .left
        case 0x7E: return bytes.starts(with: [0x1B, 0x5B, 0x32, 0x31]) ? .f10 : .other
        default: return .other
        }
    }
}
