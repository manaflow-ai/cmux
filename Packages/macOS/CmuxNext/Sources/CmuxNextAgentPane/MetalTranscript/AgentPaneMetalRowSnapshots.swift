import CmuxMetalTranscript
import CmuxMetalTranscriptCore
import CmuxNextCompat
import Foundation
#if DEBUG || CMUX_BENCH_HOOKS

/// The last rows each chat's page drew (``AgentPaneMetalPageRow``), kept so its next opening draws them in its first frame,
/// before the page runs: in memory for a chat switch, on disk for a launch, beside the chats' kept tails
/// (``AgentPaneTailCache``) and cleared with them.
nonisolated final class AgentPaneMetalRowSnapshots: Sendable {
    typealias Row = AgentPaneMetalPageRow

    /// The most rows kept of one chat, its newest, and the most bytes they take on disk.
    static let rows = 400
    static let bytes = AgentPaneTailCache.bytes
    static let chats = 24
    static let directoryName = "agent-chat-metal-rows"
    private static let version = 1

    private struct File: Codable {
        var v: Int
        var session: String
        var rows: [Row]
        var colors: [MacPageColors]?
        var look: MacPageLook?
        /// The equations in the rows, typeset, and their fonts.
        var math: [MacPageEquation]?
        var fonts: [MacPageFont]?
        /// The colours of the rows' faces (``RowFace``): each with its place, then red, green, blue and how much of it shows, of 1.
        var paints: [[Double]]?
    }

    /// A chat's rows as a launch read them, already made into items.
    struct Ready: Sendable {
        var rows: [Row]
        var items: [TranscriptItem]
        var images: [(String, String)]
    }

    private struct State {
        /// Least recently kept first.
        var memory: [(session: String, rows: [Row], kept: Date)] = []
        var disk: AgentPaneTailDisk?
        /// What the launch read, by chat, each taken once, and the names of the files there are, as far as it has read.
        var ready: [String: Ready] = [:]
        var files: Set<String> = []
        /// The theme the pages told of last, by whether it is dark.
        var colors: [Bool: MacPageColors] = [:]
        /// The look they told of last.
        var look: MacPageLook?
        /// The colours of the faces in each chat's kept rows.
        var paints: [String: [RGBA]] = [:]
    }

    // concurrency-allow: the kept rows by chat; no I/O under it.
    private let state = Mutex(State())
    /// The colours read for the rows' code while the app runs.
    let inks = AgentPaneMetalPageInks()
    /// The equations typeset for them.
    let equations = AgentPaneMetalPageEquations()

    init() {}

    /// Where the rows are kept on disk; nil keeps them in memory only.
    var disk: AgentPaneTailDisk? {
        get { state.withLock { $0.disk } }
        set { state.withLock { $0.disk = newValue } }
    }

    /// The app's folder for them, once it made its state files.
    @MainActor func useAppDisk() {
        guard disk == nil, let anchors = AgentPaneScrollAnchors.shared, let file = anchors.file else { return }
        disk = anchors.files.tails(in: file.deletingLastPathComponent().appending(path: Self.directoryName, directoryHint: .isDirectory))
    }

    /// The colours of the light and the dark theme pages had last, for rows drawn before their own page tells its.
    var colors: [MacPageColors] { state.withLock { Array($0.colors.values) } }

    func wear(_ colors: MacPageColors) { state.withLock { $0.colors[colors.dark] = colors } }

    /// The look pages had last, for the same rows.
    var look: MacPageLook? { state.withLock { $0.look } }

    func wear(_ look: MacPageLook) { state.withLock { $0.look = look } }

    /// The colours of the faces in the rows kept for chat `session`, once those were read.
    func paints(for session: String) -> [RGBA] { state.withLock { $0.paints[session] ?? [] } }

    // MARK: Keeping

    /// Keeps the newest of `rows` for chat `session`, whose faces have the colours `paints`. `streaming`: only text was added, kept at
    /// most once a second.
    func keep(_ rows: [Row], for session: String, paints: [RGBA] = [], streaming: Bool) {
        let now = Date()
        let disk = state.withLock { state -> AgentPaneTailDisk? in
            if streaming, let last = state.memory.last, last.session == session, now.timeIntervalSince(last.kept) < 1 { return nil }
            state.memory.removeAll { $0.session == session }
            state.memory.append((session, Array(rows.suffix(Self.rows)), now))
            state.paints[session] = paints
            if state.memory.count > Self.chats { state.paints[state.memory.removeFirst().session] = nil }
            if let disk = state.disk { state.files.insert(disk.url(for: session).lastPathComponent) }
            return state.disk
        }
        disk?.write(for: session) { [self] in
            state.withLock { $0.memory.last { $0.session == session }?.rows }.flatMap { Self.encoded($0, session: session, colors: colors, look: look, paints: self.paints(for: session), equations: equations) }
        }
    }

    /// `rows` as a file, as many of the newest as fit, with their clocks stopped: a time counted from an old start would
    /// read as hours.
    static func encoded(_ rows: [Row], session: String, colors: [MacPageColors] = [], look: MacPageLook? = nil, paints: [RGBA] = [],
                        equations: AgentPaneMetalPageEquations? = nil, now: Double = Date().timeIntervalSince1970 * 1000) -> Data? {
        let encoder = JSONEncoder()
        var kept: [Row] = [], size = (try? encoder.encode(colors).count) ?? 0, slots: Set<Int> = []
        for row in rows.reversed() {
            let row = row.stopped(at: now)
            guard let bytes = try? encoder.encode(row).count, size + bytes < Self.bytes - 1024 else { break }
            let more = (row.face?.slots ?? []).subtracting(slots)
            size += bytes + 1 + more.count * 64
            slots.formUnion(more)
            kept.append(row)
        }
        guard !kept.isEmpty else { return nil }
        var file = File(v: version, session: session, rows: kept.reversed(), colors: colors, look: look)
        if !slots.isEmpty { file.paints = slots.sorted().compactMap { paints.indices.contains($0) ? written(paints[$0], at: $0) : nil } }
        if let (math, fonts) = equations?.kept(for: kept), !math.isEmpty {
            (file.math, file.fonts) = (math, fonts)
            if let whole = try? encoder.encode(file), whole.count < Self.bytes { return whole }
            (file.math, file.fonts) = (nil, nil)
        }
        return try? encoder.encode(file)
    }

    /// Forgets every chat's (sign-out).
    func clear() {
        let disk = state.withLock { state -> AgentPaneTailDisk? in
            (state.memory, state.paints) = ([], [:])
            state.ready = [:]
            state.files = []
            return state.disk
        }
        inks.clear()
        equations.clear()
        disk?.clear()
    }

    // MARK: Reading

    /// Whether anything is kept for chat `session`, as far as is known with no read: a chat opened before the launch's read
    /// ended is drawn by the records path at once, not covered while a file is looked for.
    func mayHold(_ session: String) -> Bool {
        state.withLock { state in
            if state.memory.contains(where: { $0.session == session }) { return true }
            guard let disk = state.disk else { return false }
            return state.files.contains(disk.url(for: session).lastPathComponent)
        }
    }

    /// Chat `session`'s rows, from memory or its file.
    func rows(for session: String) async -> [Row]? {
        let (held, disk) = state.withLock { state in (state.memory.last { $0.session == session }?.rows, state.disk) }
        if let held { return held }
        guard let file = disk?.url(for: session) else { return nil }
        // task-owner: one read of one file, awaited by the chat opening that asked for it.
        guard let kept = await Task.detached(priority: .userInitiated, operation: { Self.read(file) }).value, kept.session == session else { return nil }
        equations.take(kept.math ?? [], fonts: kept.fonts ?? [])
        state.withLock { if $0.paints[session] == nil { $0.paints[session] = Self.painted(kept) } }
        return kept.rows
    }

    private static func written(_ color: RGBA, at place: Int) -> [Double] {
        [Double(place)] + [color.r, color.g, color.b, color.a].map { (Double($0) * 10_000).rounded() / 10_000 }
    }

    /// The colours of `file`'s faces, each in its place.
    private static func painted(_ file: File) -> [RGBA] {
        let known = (file.paints ?? []).filter { $0.count == 5 && (0..<100_000).contains($0[0]) }
        var paints = [RGBA](repeating: RGBA(0, 0, 0, 0), count: Int(known.map { $0[0] }.max() ?? -1) + 1)
        for one in known { paints[Int(one[0])] = RGBA(Float(one[1]), Float(one[2]), Float(one[3]), Float(one[4])) }
        return paints
    }

    private static func read(_ file: URL) -> File? {
        guard let data = try? Data(blockingContentsOf: file), data.count <= bytes,
              let kept = try? JSONDecoder().decode(File.self, from: data), kept.v == version, !kept.rows.isEmpty else { return nil }
        return kept
    }

    /// The launch's read of the chats written last, before any window exists (``AgentPaneMetalLaunchTails``): the task ends
    /// once their items are made.
    @discardableResult
    func start(_ directory: URL) -> Task<Void, Never> {
        // task-owner: one bounded launch read of a few small files; what it prepares is taken by the panes' openings.
        Task.detached(priority: .userInitiated) { [self] in
            let files = (try? FileManager.checked.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
            for file in AgentPaneMetalLaunchTails.newest(in: directory) {
                guard let kept = Self.read(file) else { continue }
                equations.take(kept.math ?? [], fonts: kept.fonts ?? [])
                let whole = AgentPaneMetalPageList(session: kept.session, rows: kept.rows).whole
                let ready = Ready(rows: kept.rows, items: whole.items, images: whole.images)
                state.withLock { state in
                    state.ready[kept.session] = ready
                    if state.paints[kept.session] == nil { state.paints[kept.session] = Self.painted(kept) }
                    // The newest file's, which is read first; a page that runs already knows better.
                    for colors in kept.colors ?? [] where state.colors[colors.dark] == nil { state.colors[colors.dark] = colors }
                    state.look = state.look ?? kept.look
                }
            }
            state.withLock { $0.files.formUnion(files.map(\.lastPathComponent)) }
        }
    }

    /// What the launch prepared for chat `session`, once.
    func take(_ session: String) -> Ready? {
        state.withLock { $0.ready.removeValue(forKey: session) }
    }
}

private nonisolated extension AgentPaneMetalPageRow {
    /// The row with the time its clock read at `now`, no longer counting.
    func stopped(at now: Double) -> Self {
        guard let clock else { return self }
        var row = self
        row.clock = nil
        if label == nil { row.label = clock.before + MacAgentPanePageRow.duration(now - clock.base) + clock.after }
        return row
    }
}
#endif
