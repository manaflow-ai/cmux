import Foundation

/// Loads and saves the saved windows with compare-and-swap.
///
/// The whole document (`windows`) holds every window with its lists, and a save wrote it whole:
/// 53 bytes a workspace measured on one Mac (2026-12-07), about 800 KB on each change of a window
/// of 15,000 workspaces, and refused past 1 MiB (about 19,700 workspaces).
///
/// With a daemon that keeps every list of a window in its window record
/// (`window-record-patch-v2`), a save writes the lists there as patches of what changed and the
/// windows' small fields to the head document (`WindowHeadDocument`): what a change writes does not
/// grow with what the windows list. The whole document is then written at quit, before a change
/// of one window that takes several patches, and once it has been behind for five minutes
/// (`wholeAfter`), each while it fits its limit; and whenever the records do not hold the lists.
/// `document` is the windows as they are now, whichever of the two is stored.
///
/// ``load(timeout:)`` answers the newer of the two (see there). What a launch reads when the app
/// stopped inside a save is stated at ``save(whole:writeLists:_:)``.
///
/// One read or write runs at a time (`enter`): a save, an ``update(_:)`` of another caller and a
/// load each take several requests, and one that ran between two requests of another would read
/// documents half written, or write the whole document over a save whose head document was
/// written against the revision before it.
public actor WindowStateStore {
    public static let defaultSubject = "windows"

    /// Reads every window record of an install, each with every list
    /// (`StateResourceClient.windowRecordImages`); nil from a daemon that does not keep every list
    /// of a window in its record.
    public typealias ListsReader = @Sendable (_ install: String) async throws -> [String: WindowRecordImage]?
    /// Writes the lists of `windows` (the windows the documents hold) to their window records
    /// (`WindowRecordMirror`), and deletes the records of windows that are gone.
    public typealias ListsWriter = @Sendable (_ windows: [WindowRecord]) async -> WindowListsWrite

    private let storage: any WindowProjectionStorage
    private let subject: String
    private let readLists: ListsReader?
    /// The whole document's revision, and whether it is the stored one: this store read the saved
    /// windows, or wrote the whole document and got its answer. Not after a write whose answer did
    /// not arrive: the daemon may hold it, and the next save reads before it writes.
    private var revision: UInt64 = 0
    private var revisionKnown = false
    public private(set) var document = WindowStateDocument()
    /// `document` is not the stored whole document: the head document and the window records hold
    /// what changed, or a write of it failed. The next whole write writes it though nothing changes.
    private var ahead = false
    /// Since when `document` is ahead of the stored whole document, and how long it may stay so
    /// before a save writes the whole document again: a build without the head document reads the
    /// whole one alone, and so does this build when the records cannot be read.
    private var behindSince: ContinuousClock.Instant?
    private let wholeAfter: Duration
    private let now: @Sendable () -> ContinuousClock.Instant
    /// The stored head document with its revision, and whether this store read or wrote it.
    private var headRevision: UInt64 = 0
    private var headKnown = false
    private var storedHead: WindowHeadDocument?
    /// A read or write runs, and the ones that wait for it, in order.
    private var busy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    /// `subject` scopes the document; use one per profile/device when several
    /// Macs share a daemon. Without `readLists` the whole document is the only one read.
    public init(connection: DaemonConnection, subject: String = WindowStateStore.defaultSubject, readLists: ListsReader? = nil) {
        self.init(storage: connection, subject: subject, readLists: readLists)
    }

    public init(storage: any WindowProjectionStorage, subject: String = WindowStateStore.defaultSubject,
                readLists: ListsReader? = nil, wholeAfter: Duration = .seconds(300),
                now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }) {
        self.storage = storage
        self.subject = subject
        self.readLists = readLists
        self.wholeAfter = wholeAfter
        self.now = now
    }

    /// The store of the app's daemon: the lists are read from `connection`'s window records while
    /// `keepsEveryList` answers that its daemon keeps every list of a window there
    /// (`window-record-patch-v2`; asked at each read, since a connection reconnects to another daemon).
    public init(connection: DaemonConnection, keepsEveryList: @escaping @Sendable () async -> Bool) {
        self.init(storage: connection, readLists: { install in
            guard await keepsEveryList() else { return nil }
            return try await connection.state.windowRecordImages(installID: install)
        })
    }

    /// Fetches the saved windows (empty when none or schema unknown). `timeout` replaces the
    /// control-plane deadline (the launch read waits out a daemon still starting, #26681).
    ///
    /// The whole document, unless the head document was written against the whole document's
    /// revision as it is now: then the whole document was not written since with other windows,
    /// the head document with the records' lists is the newer state (the app stopped without its
    /// quit's write, or the whole document is past its size limit), and that is answered. A whole
    /// document written since (the quit's, a build without the head document) has another revision
    /// and is the newest; one written since with the body it had keeps its revision (the daemon
    /// writes nothing then), and the head document read with it was written after it or says the
    /// same. A head document naming a window whose record is gone or was last written by a build
    /// that does not keep every list in it (`WindowRecordImage.holdsEveryList`), and a daemon that
    /// no longer keeps every list, answer the whole document.
    ///
    /// A read that fails throws, the head document's and the records' as the whole document's:
    /// the older of two states is not answered for the newer one that could not be read, since the
    /// first save after it would replace the newer.
    @discardableResult
    public func load(timeout: Duration? = nil) async throws -> WindowStateDocument {
        await enter()
        defer { leave() }
        return try await loadNow(timeout: timeout)
    }

    private func loadNow(timeout: Duration?) async throws -> WindowStateDocument {
        let (whole, wholeRevision) = try await loadWhole(timeout: timeout)
        guard let readLists, let head = try await readHead(timeout: timeout), head.wholeRevision == wholeRevision,
              let lists = try await readLists(head.listsInstall),
              let restored = head.restored(lists: lists, whole: whole) else {
            revisionKnown = true
            return whole
        }
        document = restored
        ahead = restored != whole
        revisionKnown = true
        return restored
    }

    /// The saved windows as this store last read or wrote them, read once when it has not.
    public func saved() async throws -> WindowStateDocument {
        await enter()
        defer { leave() }
        if !revisionKnown { _ = try await loadNow(timeout: nil) }
        return document
    }

    /// Applies `change` to the latest whole document and writes it. On a CAS
    /// conflict (another window or device saved first) it reloads, reapplies
    /// the change, and retries, so per-window upserts from several windows
    /// never overwrite each other.
    @discardableResult
    public func update(_ change: @Sendable (inout WindowStateDocument) -> Void) async throws -> WindowStateDocument {
        await enter()
        defer { leave() }
        return try await updateNow(change)
    }

    @discardableResult
    private func updateNow(_ change: @Sendable (inout WindowStateDocument) -> Void) async throws -> WindowStateDocument {
        var attempts = 0
        // wakeup-allow: bounded CAS retry (3 attempts), each reloads the document from the daemon
        while true {
            var next = document
            change(&next)
            // Nothing to store: no durable write (a no-op focus or selection
            // action answers without a daemon round trip).
            if next == document, !ahead { return next }
            do {
                revision = try await storage.putWindowProjection(
                    subject: subject, schemaVersion: WindowStateDocument.schemaVersion,
                    value: try next.jsonValue(), expectedRevision: revision)
                revisionKnown = true
                document = next
                ahead = false
                return next
            } catch DaemonError.command(_, let message, _, _, _) where message.contains("revision conflict") && attempts < 3 {
                attempts += 1
                _ = try await loadNow(timeout: nil)
            } catch where PersonalWriteLedger.isUnanswered(error) || error is CancellationError {
                // The daemon may hold this write, at a revision this store was not told.
                revisionKnown = false
                throw error
            }
        }
    }

    /// Applies `change` and stores the windows. `writeLists` writes every window's lists to the
    /// window records, deletes the records of windows that are gone, and answers whether the
    /// records hold every list now (`WindowListsWrite.install`).
    ///
    /// They do: the head document is written, when it changed, and nothing of the size of the
    /// lists. They do not (a daemon without `window-record-patch-v2`, a write that failed): the
    /// whole document is written, as ``update(_:)`` writes it.
    ///
    /// `whole` writes the whole document, and first: the quit's save (for a build without the head
    /// document and for the launch snapshot; the next launch then reads that one document, as it
    /// did before there was a head document), and a save whose lists take several patches for one
    /// window (`WindowRecordMirror.takesSeveralPatches`). So does a save made once the whole document
    /// has been behind for `wholeAfter`: what reads the whole document alone (a build without the
    /// head document, this one when the records cannot be read) then lacks the changes of five
    /// minutes at most. Its revision moves, so a launch reads it whatever is written after it. Two cases go on as a save without `whole`: past its size limit
    /// the write is refused; and when the daemon holds that very body the revision stays, and a
    /// head document written against it is still the one read.
    ///
    /// The order of a save without `whole`: the stored head document first stops naming the windows
    /// that are gone, then the lists are written and the gone windows' records deleted, then the
    /// head document is written. So a head document never names a window whose record is gone, and
    /// no save removes what the one before stored until its own is: wherever the app stops, a
    /// launch finds every window record and reads the whole document or a head document it can
    /// read. A patch is one write of one record (its lists and the small fields a record keeps), so
    /// each window read from its record is one the window was (`WindowHeadDocument.restored`).
    /// What a stop inside such a save can still leave is windows that were not so together: a
    /// workspace this save moved between two windows is listed by both or by neither (the launch
    /// keeps it in the front one, or lists it again), a window this save opened is not named yet,
    /// a window keeps the frame of the save before, and a window whose change took several patches
    /// (the whole document past its limit) lists part of it and shows a workspace it lists
    /// (`WindowHeadDocument.restored`). Nothing stored is lost in any of them.
    ///
    /// Returns the write of the lists that the daemon refused; throws when a document is not stored.
    @discardableResult
    public func save(whole: Bool = false, writeLists: ListsWriter,
                     _ change: @Sendable (inout WindowStateDocument) -> Void) async throws -> (any Error)? {
        await enter()
        defer { leave() }
        // What the change leaves as it is (the fields no save states) comes from the stored windows.
        if !revisionKnown { _ = try await loadNow(timeout: nil) }
        apply(change)
        if !ahead { behindSince = nil } else if behindSince == nil { behindSince = now() }
        if whole || behindSince.map({ now() - $0 >= wholeAfter }) == true {
            let stored = (try? await updateNow(change)) != nil
            // Refused or failed: the next attempt is `wholeAfter` later, not at each save.
            behindSince = stored ? nil : now()
            // A conflict read the stored windows again: they hold the change once more.
            apply(change)
            if stored {
                let readsHead = try await headIsRead()
                if !readsHead { return await writeLists(document.windows).failure }
            }
        }
        if readLists != nil { try await dropGoneWindowsFromHead() }
        let written = await writeLists(document.windows)
        guard let install = written.install else {
            try await updateNow(change)
            return written.failure
        }
        try await writeHead { [document] _, wholeRevision in
            WindowHeadDocument(document: document, wholeRevision: wholeRevision, listsInstall: install)
        }
        return written.failure
    }

    /// Waits for the read or write that runs, then runs: the one before hands over (`leave`).
    private func enter() async {
        guard busy else {
            busy = true
            return
        }
        await withCheckedContinuation { waiting.append($0) }
    }

    private func leave() {
        if waiting.isEmpty { busy = false } else { waiting.removeFirst().resume() }
    }

    /// `document` with `change`: ahead of the stored whole document when that changed it.
    private func apply(_ change: @Sendable (inout WindowStateDocument) -> Void) {
        var next = document
        change(&next)
        guard next != document else { return }
        document = next
        ahead = true
    }

    public func save(window: WindowRecord) async throws {
        try await update { $0.upsert(window) }
    }

    private var headSubject: String { WindowHeadDocument.subject(of: subject) }

    /// Fetches the stored whole document with its revision: `document` is then what the daemon holds.
    private func loadWhole(timeout: Duration?) async throws -> (WindowStateDocument, UInt64) {
        let projection = try await storage.windowProjection(subject: subject, timeout: timeout)
        revision = projection.revision
        ahead = false
        if projection.schemaVersion == WindowStateDocument.schemaVersion, projection.value != .null {
            document = (try? WindowStateDocument(jsonValue: projection.value)) ?? WindowStateDocument()
        } else {
            document = WindowStateDocument()
        }
        return (document, projection.revision)
    }

    @discardableResult
    private func readHead(timeout: Duration?) async throws -> WindowHeadDocument? {
        let projection = try await storage.windowProjection(subject: headSubject, timeout: timeout)
        headRevision = projection.revision
        headKnown = true
        if projection.schemaVersion == WindowHeadDocument.schemaVersion, projection.value != .null {
            storedHead = try? WindowHeadDocument(jsonValue: projection.value)
        } else {
            storedHead = nil
        }
        return storedHead
    }

    /// Whether a launch reads the head document: it was written against the whole document's
    /// revision as it is now.
    private func headIsRead() async throws -> Bool {
        guard readLists != nil else { return false }
        if !headKnown { try await readHead(timeout: nil) }
        return storedHead?.wholeRevision == revision
    }

    /// The stored head document stops naming the windows `document` no longer holds, before their
    /// records are deleted. A window leaves the saved windows seldom (closed ones stay, as closed):
    /// most saves find nothing to drop and write nothing here.
    private func dropGoneWindowsFromHead() async throws {
        let kept = Set(document.windows.map(\.id))
        try await writeHead { stored, _ in
            guard var stored, stored.document.windows.contains(where: { !kept.contains($0.id) }) else { return nil }
            stored.document.windows.removeAll { !kept.contains($0.id) }
            return stored
        }
    }

    /// Writes the head document `make` answers for the stored one and the whole document's
    /// revision (nil: leave it), unless it is the stored one. Another writer's head document (a
    /// second app on this daemon) is read and `make` asked again, three times at most.
    private func writeHead(_ make: @Sendable (_ stored: WindowHeadDocument?, _ wholeRevision: UInt64) -> WindowHeadDocument?) async throws {
        for attempt in 0..<4 {
            if !headKnown { try await readHead(timeout: nil) }
            guard let head = make(storedHead, revision), head != storedHead else { return }
            do {
                headRevision = try await storage.putWindowProjection(
                    subject: headSubject, schemaVersion: WindowHeadDocument.schemaVersion,
                    value: try head.jsonValue(), expectedRevision: headRevision)
                storedHead = head
                return
            } catch DaemonError.command(_, let message, _, _, _) where message.contains("revision conflict") && attempt < 3 {
                headKnown = false
            } catch {
                // Stored or not (a write whose answer did not arrive): read before the next write.
                headKnown = false
                throw error
            }
        }
    }
}
