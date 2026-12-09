public import CmuxNextDaemon

/// Each asked live terminal's foreground program (nil: its shell only, or no
/// answer in time). A terminal missing from it was not asked.
public typealias RunningPrograms = [SurfaceID: String?]

extension Dictionary where Key == SurfaceID, Value == String? {
    /// The programs, unique and sorted.
    public var programNames: [String] { Set(values.compactMap { $0 }).sorted() }

    /// Whether every terminal in `tabs` was asked, so its answer can stand in for asking again.
    public func covers(_ tabs: [TabModel]) -> Bool { tabs.allSatisfy { keys.contains($0.surface) } }

    /// `answers` as programs: a terminal of `tabs` that gave no answer counts as running what `unanswered` says (nil:
    /// running none).
    @MainActor public init(_ answers: [SurfaceID: ProcessAnswer], of tabs: [TabModel], unanswered: (@MainActor (TabModel) -> String)?) {
        var bySurface: [SurfaceID: TabModel] = [:]
        for tab in tabs where bySurface[tab.surface] == nil { bySurface[tab.surface] = tab }
        var programs: [SurfaceID: String?] = [:]
        for (surface, answer) in answers {
            switch answer {
            case .program(let program): programs[surface] = .some(program)
            case .noAnswer: programs[surface] = .some(bySurface[surface].flatMap { tab in unanswered?(tab) })
            }
        }
        self = programs
    }

    /// The same, a terminal that gave no answer counted as running its tab title when `unansweredRunsTitle` (a person's
    /// close: only a confirmed "no program" closes with no question and no undo toast), else as running none.
    @MainActor public init(_ answers: [SurfaceID: ProcessAnswer], of tabs: [TabModel], unansweredRunsTitle: Bool) {
        if unansweredRunsTitle { self.init(answers, of: tabs, unanswered: { tab in tab.displayTitle }) } else { self.init(answers, of: tabs, unanswered: nil) }
    }
}

/// What a close's read of one live terminal found: its foreground program (nil: its shell only), or no answer in time
/// (the daemon is slow or not connected), which never confirms that no program runs.
public enum ProcessAnswer: Equatable, Sendable {
    case program(String?)
    case noAnswer

    /// Maximum simultaneous `readProcessInfo` RPCs per daemon connection: well under the
    /// daemon's 256-slot per-connection request queue so bulk closes never overflow it.
    public static let maxConcurrentReads = 16

    /// Runs `read` for each unique surface in `surfaces` with at most `maxConcurrent` RPCs in flight at once.
    public static func bounded(
        surfaces: [SurfaceID],
        maxConcurrent: Int = maxConcurrentReads,
        read: @escaping @Sendable (SurfaceID) async -> ProcessAnswer
    ) async -> [SurfaceID: ProcessAnswer] {
        guard !surfaces.isEmpty else { return [:] }
        var unique: [SurfaceID] = []
        unique.reserveCapacity(surfaces.count)
        var seen = Set<SurfaceID>()
        seen.reserveCapacity(surfaces.count)
        for surface in surfaces where seen.insert(surface).inserted {
            unique.append(surface)
        }
        let limit = max(1, min(maxConcurrent, unique.count))
        return await withTaskGroup(of: (SurfaceID, ProcessAnswer).self) { group in
            var next = 0
            while next < limit, !Task.isCancelled {
                let surface = unique[next]
                next += 1
                guard group.addTaskUnlessCancelled(operation: { (surface, await read(surface)) }) else {
                    break
                }
            }
            var answers: [SurfaceID: ProcessAnswer] = Dictionary(minimumCapacity: unique.count)
            for await (surface, answer) in group {
                answers[surface] = answer
                if next < unique.count, !Task.isCancelled {
                    let surface = unique[next]
                    next += 1
                    _ = group.addTaskUnlessCancelled { (surface, await read(surface)) }
                }
            }
            return answers
        }
    }
}

extension Dictionary where Key == SurfaceID, Value == ProcessAnswer {
    /// The programs of the terminals that answered, unique and sorted.
    public var programNames: [String] {
        Set(values.compactMap { answer -> String? in if case .program(let program) = answer { return program }; return nil }).sorted()
    }
}

extension DaemonService {
    /// The live terminals of every workspace: what a quit that ends the sessions ends.
    @MainActor public var liveTerminalCount: Int {
        store.workspaces.flatMap(\.screens).flatMap(\.panes).flatMap(\.tabs)
            .filter { $0.kind == .pty && !$0.dead && !ProvisionalTab.isProvisional(surface: $0.surface) }.count
    }

    /// What each live terminal of `tabs` answered: one bounded read (1 s) per terminal, with concurrency
    /// capped at ``ProcessAnswer/maxConcurrentReads``. With no connection, none answers. A stand-in (a terminal
    /// still opening) has no process to ask and runs nothing yet: never asked.
    /// `tabClose`: a tab close's read, where a background task's viewer answers no program: closing its tab leaves the
    /// task running (``TerminalProcessInfoRequest/Response/programATabCloseAsksAbout``).
    @MainActor public func processAnswers(of tabs: [TabModel], tabClose: Bool = false) async -> [SurfaceID: ProcessAnswer] {
        let terminals = tabs.filter { $0.kind == .pty && !$0.dead && !ProvisionalTab.isProvisional(surface: $0.surface) }
        guard let connection, !terminals.isEmpty else {
            var none: [SurfaceID: ProcessAnswer] = [:]
            for tab in terminals { none[tab.surface] = .noAnswer }
            return none
        }
        await closeReadStarts() // a test may hold the read here (debug.close.hold, DEBUG and bench builds)
        return await ProcessAnswer.bounded(surfaces: terminals.map(\.surface)) { surface in
            await connection.readProcessInfo(surface, timeout: .seconds(1)).map {
                ProcessAnswer.program(tabClose ? $0.programATabCloseAsksAbout : $0.runningProgram)
            } ?? ProcessAnswer.noAnswer
        }
    }

    /// Each live terminal of `tabs`' foreground program, or nil when it runs none (``processAnswers(of:)``). One gesture
    /// asks once and passes this on (a close's question, then its undo toast decision).
    /// `unanswered`: what a terminal that gave no answer (or every terminal, with no connection) counts as running;
    /// nil counts it as running none.
    @MainActor public func runningPrograms(of tabs: [TabModel], unanswered: (@MainActor (TabModel) -> String)? = nil) async -> RunningPrograms {
        // No connection: nothing was asked (the base answer, an empty map), unless no answer counts as a program.
        guard connection != nil || unanswered != nil else { return [:] }
        return RunningPrograms(await processAnswers(of: tabs), of: tabs, unanswered: unanswered)
    }

    /// The foreground programs other than the shell in `workspace`'s live terminals, one per terminal, asked concurrently
    /// with a short deadline. A terminal that does not answer counts as idle rather than blocking the close.
    @MainActor public func runningProgramNames(in workspace: WorkspaceModel) async -> [String] {
        await runningPrograms(of: workspace.screens.flatMap(\.panes).flatMap(\.tabs)).programNames
    }
}
