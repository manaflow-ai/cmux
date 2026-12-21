public import AppKit
import CmuxNextCompat
import CmuxNextHibernation
import CmuxNextPages
import ImageIO
public import CmuxNextDesign
public import CmuxNextWakeups

/// The agent panes' last pages, saved at quit and drawn under each pane at launch until its live page
/// paints, so a relaunch never shows an empty agent pane (sweep 4a). One image per tab, named with its
/// point scale; a save replaces the whole set. Each image is handed out once per launch. A JPEG or a PNG,
/// as `CGImage.pageImageData` encodes it.
///
/// The launch reads and decodes every saved page off the main thread from its start
/// (``prefetch(on:keep:mark:)``, called in the app's `main` before `NSApplication.run`, so before any
/// window exists). A pane asks with ``take(_:size:appearance:)`` at its first frame and never waits: it gets
/// its page when the read has ended (``LaunchRead``: no main-actor hop), else nothing (it shows its loading
/// state, as with no saved page).
///
/// A released page's kept frame is a file. The few kept or asked for last stay decoded as well (``readyLimits``),
/// so the pane that shows one again draws it in the turn it asks. One that is a file only is read and decoded off
/// the main thread (``prepare(_:)`` ahead of the ask, else at the ask): the pane gets nothing in that turn and
/// hears when it is ready (``whenReadEnds(_:_:)``). No ask opens a file or decodes a picture on the main thread.
///
/// ```swift
/// let images = AgentPaneLaunchImages(state: stateDirectory)
/// images.prefetch(on: work, mark: { DebugTimings.markLaunch($0) })
/// ```
public final class AgentPaneLaunchImages {
    /// The folder of the saved pages in the tag's state directory.
    public static let directoryName = "agent-pane-images"
    /// A larger file is not read.
    nonisolated static let maximumBytes = 8 << 20
    /// The most saved pages one launch reads (one per pane on screen at the last quit).
    nonisolated static let maximumFiles = 64

    nonisolated let directory: URL?
    /// Saves the pages while the app runs (``AgentLaunchPictures``), so a launch after a crash or a kill has them too.
    public var pictures: AgentLaunchPictures?
    /// Whether the last quit saved any page: a directory listing, for a lane thread (``CEFLaunchPrefetch``: a page on
    /// screen at the quit is a Chromium page by default, so its framework is read before the first window).
    public nonisolated var savedPagesExist: @Sendable () -> Bool {
        let directory = directory
        return { directory.map { !((try? FileManager.checked.contentsOfDirectory(atPath: $0.path)) ?? []).isEmpty } ?? false }
    }
    /// Reads the saved pages.
    private let reader: LaunchFileReader
    /// Drops the read's pages after ``prefetch(on:keep:mark:)``'s `keep`.
    private let discard: DemandTimer
    /// Released pages' kept frames (AgentPageHibernation): a page built again draws its old frame until
    /// it paints, as at launch. The record is the row; its frame's encoded bytes are a file of `heldFrames`,
    /// so a hidden chat costs app memory a record, not its picture (100 hidden chats held 50 to 200 MB of PNGs).
    private var held: [String: Held] = [:]
    /// The held frames' files (a temporary directory of this launch, under its disk budget, oldest out first).
    private lazy var heldFrames = HibernationSnapshots(capacityBytes: Self.heldFramesCapacity)
    /// The held frames' disk budget: 256 MB is 130 to 500 chat frames at 2x.
    nonisolated static let heldFramesCapacity = 256 << 20
    /// The held frames kept decoded, the least recently used out first: what ``takePicture(_:size:appearance:where:)``
    /// hands out. Every other held frame is a file only.
    private var ready: DecodedPictures
    /// The most held frames kept decoded, and the most bytes of their pixels: a 1,600 by 1,000 point pane's frame
    /// at 2x is 25.6 MB, so five of those. A session of 1,500 workspaces holds no more than this decoded.
    nonisolated static let readyLimits = DecodedPictures.Limits(count: 6, bytes: 128 << 20)
    /// The held frames being read and decoded off the main thread, by key, each until its read ends (one whose key
    /// was dropped or held again meanwhile ends too, and its result is discarded).
    private var decodes: [String: Task<Void, Never>] = [:]
    /// What runs once a key's read ends: the pane that asked before then (``whenReadEnds(_:_:)``).
    private var decodeWaiters: [String: @MainActor () -> Void] = [:]
    /// Counts the frames held: tells a key's frame from the one held for it before (``Held/serial``).
    private var holds = 0
    /// What became of released pages' held frames since launch, by event (``noteKeptPicture(_:)``), for diagnostics and tests.
    public private(set) var keptPictureEvents: [String: Int] = [:]
    /// This Mac's machine id: its tabs keep the bare tab id as their key here (``slot(_:machine:)``).
    public var localMachine: () -> String? = { nil }
    /// The launch read of the saved pages, decoded, by tab key (``prefetch(on:keep:mark:)``); nil before it
    /// starts and once its pages are dropped.
    private var read: LaunchRead<[String: Page]>?
    /// The saved pages handed out (each once per launch).
    private var taken: Set<String> = []
    /// The read's pages once its end reached the main thread (``MainDelivery``): a pane told then gets its page
    /// even before ``LaunchRead/value`` is set on that turn.
    private var delivered: [String: Page]?
    /// What runs once the read ends, by key: the panes that asked before it did (``whenReadEnds(_:_:)``).
    private var readWaiters: [String: @MainActor () -> Void] = [:]
    /// Records a launch mark.
    private var mark: @Sendable (String) -> Void = { _ in }
    /// Whether the read's results were dropped (``prefetch(on:keep:mark:)`` then starts no new read).
    private var readDropped = false

    /// A saved page, decoded, with its point size.
    private nonisolated struct Page: Sendable {
        let image: CGImage
        let size: NSSize
    }

    /// A released page's kept frame: its dormant record (the frame's point size and look), and where it was taken.
    ///
    /// A page's picture is of its web contents, which are not always the whole content area of its pane: a New Tab
    /// page lies under its address row. Kept and asked for by one size, such a picture was never found again, and a
    /// Chromium chat's, declared a point taller than the area, neither.
    private nonisolated struct Held: Sendable {
        var record: DormantRecord
        /// Where the frame's pixels go in the content area: points, origin top-left, y down (``AgentPagePicture/page``).
        var page: CGRect
        /// The content area's size when the frame was taken: what a pane asks with (``AgentPagePicture/pane``).
        var pane: CGSize
        /// Which hold this is: a read that ends after its key was dropped or held again finds another.
        var serial: Int
    }

    /// Where a held frame not kept decoded is read from: its file, or the picture still in memory while that is written.
    private nonisolated enum KeptSource: Sendable {
        case file(URL)
        case image(CGImage)
    }

    /// How far an asking pane's content area may be from the one a frame was taken in and still be the same area, in
    /// points: layout rounds a fraction of a point either way.
    nonisolated static let paneTolerance: CGFloat = 0.5

    /// Whether a pane whose content area is `asked` is the one a frame taken in `pane` was kept for. A pane not laid
    /// out yet (zero) asks for whatever is kept.
    nonisolated static func isSamePane(_ asked: CGSize, _ pane: CGSize) -> Bool {
        asked == .zero || (abs(asked.width - pane.width) <= paneTolerance && abs(asked.height - pane.height) <= paneTolerance)
    }

    /// - Parameters:
    ///   - directory: The saved pages' folder; nil keeps none.
    ///   - reader: Reads them; default from disk (tests record where it runs, or hold it).
    ///   - clock: Times ``prefetch(on:keep:mark:)``'s `keep`; tests pass their own.
    public convenience init(directory: URL?, reader: LaunchFileReader = LaunchFileReader(), clock: any Clock<Duration> = ContinuousClock()) {
        self.init(directory: directory, reader: reader, clock: clock, ready: Self.readyLimits)
    }

    /// - Parameter ready: The ceiling of the held frames kept decoded (tests pass a small one).
    init(directory: URL?, reader: LaunchFileReader, clock: any Clock<Duration>, ready: DecodedPictures.Limits) {
        self.directory = directory
        self.reader = reader
        self.ready = DecodedPictures(limits: ready)
        discard = DemandTimer(owner: "agent-pane.launch-images.keep", clock: clock)
    }

    /// The saved pages in `state`, the tag's state directory (beside its launch snapshot).
    public convenience init(state: URL?) {
        self.init(directory: state?.appending(path: Self.directoryName, directoryHint: .isDirectory))
    }

    /// Starts reading and decoding every saved page on `work`'s files lane at once; a later call does nothing.
    ///
    /// - Parameters:
    ///   - work: The app's blocking-work lanes.
    ///   - keep: How long the pages no pane took stay in memory (decoded pages are large), from now.
    ///   - mark: Records the launch marks `agent_pane.launch_images_read` (on the lane, when the pages are
    ///     decoded: a pane asking after that gets its page) and `agent_pane.launch_image_missed` (a pane
    ///     asked before that and showed its loading state).
    /// - Returns: A task that ends with the read (tests await it).
    @discardableResult
    public func prefetch(on work: BackgroundWork, keep: Duration = .seconds(30),
                         mark: @escaping @Sendable (String) -> Void = { _ in }) -> Task<Void, Never>? {
        guard let directory, read == nil, !readDropped else { return nil }
        self.mark = mark; Self.prefetchMetalTranscript(beside: directory) // DEBUG: the Metal prototype's chats, for the same first frames
        let reader = reader
        let read = LaunchRead(on: work) { [weak self] in
            let pages = Self.readAll(in: directory, reader)
            mark("agent_pane.launch_images_read")
            // The panes that asked too early hear of it on the main thread's next turn.
            MainDelivery().run { self?.readEnded(pages) }
            return pages
        }
        self.read = read
        // A deadline: the pages no pane took by then are dropped (decoded pages are large).
        discard.schedule(after: keep) { @MainActor [weak self] in self?.dropRead() }
        // task-owner: ends with the read; only tests await it.
        return Task { _ = await read.finished() }
    }

    /// Drops the read's results that no pane took.
    private func dropRead() {
        read = nil
        delivered = nil
        readWaiters = [:]
        readDropped = true
    }

    /// The read ended: each pane that asked before it did asks again (``whenReadEnds(_:_:)``).
    private func readEnded(_ pages: [String: Page]) {
        guard read != nil else { return }
        delivered = pages
        let waiting = readWaiters
        readWaiters = [:]
        for body in waiting.values { body() }
    }

    /// When a pane asked for `key`'s page before the launch read ended (``take(_:size:appearance:)`` gave nil and
    /// marked `agent_pane.launch_image_missed`), runs `body` on the main thread once the read ends, so the pane can
    /// ask again and draw its page then instead of its loading state until the live page paints. One waiter per
    /// key: a later call for a waiting key keeps the first. False, and `body` never runs, when no read is under
    /// way (it ended, was dropped, or never started).
    ///
    /// The same for a released page's held frame that is being read and decoded off the main thread (the ask found
    /// it a file only): `body` runs once that read ends, whether the frame is ready, could not be read, or was
    /// dropped meanwhile; the pane asks again and gets what there is.
    @discardableResult
    public func whenReadEnds(_ key: String, _ body: @escaping @MainActor () -> Void) -> Bool {
        if decodes[key] != nil {
            if decodeWaiters[key] == nil { decodeWaiters[key] = body }
            return true
        }
        guard read != nil, delivered == nil else { return false }
        if readWaiters[key] == nil { readWaiters[key] = body }
        return true
    }

    /// `key`'s last page for its pane's first frame, at once, never waiting (``takePicture(_:size:appearance:where:)``,
    /// the picture alone).
    public func take(_ key: String, size: NSSize = .zero, appearance: NSAppearance.Name? = nil) -> NSImage? {
        takePicture(key, size: size, appearance: appearance)?.image
    }

    /// `key`'s last page for its pane's first frame, with where its pixels go in the pane's content area, at once,
    /// never waiting. A released page's frame comes first, once, when it was taken in a content area of `size`
    /// (``isSamePane(_:_:)``; zero: not laid out yet) and in `appearance`: after a resize or a light/dark switch the
    /// pane shows its loading state instead. Then the page the last quit saved, once, if the launch read has ended;
    /// before then nil (the pane shows its loading state, as with no saved page).
    ///
    /// An ask a kept frame does not answer leaves it kept: the ask that matches (the pane laid out, or in its own
    /// look again) still finds it, and so does the hover card (``lastPage(_:appearance:)``). It goes when it is
    /// handed out, and with ``drop(_:)``.
    ///
    /// A kept frame is handed out decoded, a finished bitmap, and only when it is one now. One that is a file only
    /// starts its read off the main thread and the ask gets nil (not the older page of the last quit either: the
    /// newer one is coming); ``whenReadEnds(_:_:)`` then tells the pane when to ask again.
    ///
    /// - Parameter covers: Whether the pane may draw this picture for its page; a picture it may not draw is not
    ///   handed out and stays kept.
    public func takePicture(_ key: String, size: NSSize = .zero, appearance: NSAppearance.Name? = nil,
                            where covers: (NSImage) -> Bool = { _ in true }) -> AgentPagePicture? {
        if let kept = held[key] {
            if kept.record.appearance != appearance?.rawValue {
                noteKeptPicture("other-look")
            } else if !Self.isSamePane(size, kept.pane) {
                noteKeptPicture("other-area")
            } else if let frame = ready.use(key) {
                let image = NSImage(cgImage: frame, size: kept.page.size)
                if covers(image) {
                    drop(key)
                    noteKeptPicture("found")
                    return AgentPagePicture(image: image, page: kept.page, pane: kept.pane)
                }
            } else {
                readAhead(key)
                if decodes[key] != nil {
                    noteKeptPicture("reading")
                    return nil
                }
            }
        }
        guard let read else { return nil }
        guard let pages = delivered ?? read.value else {
            mark("agent_pane.launch_image_missed")
            return nil
        }
        guard let page = pages[key], !taken.contains(key) else { return nil }
        let image = NSImage(cgImage: page.image, size: page.size)
        guard covers(image) else { return nil }
        taken.insert(key)
        return AgentPagePicture(filling: image)
    }

    /// `key`'s last page without handing it out: a released page's held frame, else the page the last quit saved
    /// while the launch read keeps it. The hover card's miniature shows it for a chat not on screen since (#51768).
    /// A held frame taken in the other light or dark look than `appearance` is skipped, as ``take(_:size:appearance:)`` does.
    ///
    /// It opens no file: a held frame that is a file only starts its read off the main thread and is not returned
    /// by this call (``lastPageRead(_:appearance:)`` waits for it).
    public func lastPage(_ key: String, appearance: NSAppearance.Name? = nil) -> CGImage? {
        if let record = held[key]?.record, appearance == nil || record.appearance == nil || record.appearance == appearance?.rawValue {
            if let frame = ready.peek(key) ?? heldFrames.memoryImage(for: key) { return frame }
            readAhead(key)
        }
        return (delivered ?? read?.value)?[key]?.image
    }

    /// ``lastPage(_:appearance:)``, waiting for a held frame that is a file only to be read and decoded off the
    /// main thread: the hover card's miniature of a chat released long ago.
    public func lastPageRead(_ key: String, appearance: NSAppearance.Name? = nil) async -> CGImage? {
        let page = lastPage(key, appearance: appearance)
        guard let decode = decodes[key] else { return page }
        await decode.value
        return lastPage(key, appearance: appearance) ?? page
    }

    /// Reads and decodes the held frames of `keys` off the main thread ahead of their panes' asks, the likeliest
    /// first: the tabs a person can switch to next (the other tabs of a pane on screen, the nearest first). A key
    /// with no held frame is skipped, so a caller passes every tab, released or not. Only as many as are kept
    /// decoded count (``readyLimits``); the rest stay files, read when asked for.
    public func prepare(_ keys: [String]) {
        // The likeliest last, so it is the most recently used and the last to go.
        for key in keys.filter({ held[$0] != nil }).prefix(ready.limits.count).reversed() {
            if ready.use(key) != nil { continue }
            guard decodes.count < ready.limits.count else { continue }
            readAhead(key)
        }
    }

    /// Starts reading and decoding `key`'s held frame off the main thread, unless it is decoded or being read.
    private func readAhead(_ key: String) {
        guard let kept = held[key], decodes[key] == nil, !ready.contains(key) else { return }
        let source: KeptSource
        if let image = heldFrames.memoryImage(for: key) {
            source = .image(image)
        } else if let url = heldFrames.fileURL(for: key) {
            source = .file(url)
        } else {
            held[key] = nil // the store's budget let it go
            return
        }
        let serial = kept.serial, reader = reader
        // task-owner: one read and decode; `decodes` holds it until it ends, and a key dropped meanwhile discards its result
        decodes[key] = Task { [weak self] in
            let frame = await Self.decoded(source, reader)
            self?.readAheadEnded(key, serial: serial, frame)
        }
    }

    /// A held frame as a finished bitmap: its file read and decoded, or its picture still in memory drawn once. Off
    /// the main thread.
    @concurrent private nonisolated static func decoded(_ source: KeptSource, _ reader: LaunchFileReader) async -> CGImage? {
        switch source {
        case .file(let url): return reader.image(at: url, maximumBytes: heldFramesCapacity).map { DecodedPictures.bitmap(of: $0) }
        case .image(let image): return DecodedPictures.bitmap(of: image)
        }
    }

    /// `key`'s read for the hold `serial` ended with `frame` (nil: its file is gone or not a picture). The frame is
    /// kept decoded when the key still holds that frame (not dropped or held again meanwhile), and the pane that
    /// asked hears (``whenReadEnds(_:_:)``).
    private func readAheadEnded(_ key: String, serial: Int, _ frame: CGImage?) {
        decodes[key] = nil
        let waiter = decodeWaiters.removeValue(forKey: key)
        if held[key]?.serial == serial, !ready.contains(key) {
            // A frame that cannot be read is no frame: the next ask says so at once.
            if let frame, ready.fits(frame) {
                ready.insert(frame, for: key)
                noteKeptPicture("read")
            } else {
                drop(key)
                noteKeptPicture("unread")
            }
        }
        waiter?()
    }

    /// Counts `event` (``keptPictureEvents``) and writes it to the input journal (bench and Debug builds), as
    /// `kept-picture EVENT`:
    /// - `kept`, `refused`: a released page's frame was held, or was not (it could not be encoded, or is larger than
    ///   the whole ceiling); `none`: a release whose page gave no frame at all.
    /// - `found`: an ask was handed its frame, decoded. `reading`: an ask found a file only, and its read started.
    /// - `read`, `unread`: a read ended with a frame, or without one.
    /// - `other-area`, `other-look`: an ask a held frame did not answer, by why.
    func noteKeptPicture(_ event: String) {
        keptPictureEvents[event, default: 0] += 1
        PagePictureJournal.note("kept-picture \(event)")
    }

    /// Holds `frame` as tab `key`'s frame until ``take(_:size:appearance:)`` or ``drop(_:)``: a picture of a whole
    /// content area of `size` (a page with no native row above it).
    @discardableResult
    public func hold(_ key: String, _ frame: CGImage, size: NSSize, appearance: NSAppearance.Name?) async -> Bool {
        await hold(key, frame, page: CGRect(origin: .zero, size: size), pane: size, appearance: appearance)
    }

    /// Holds `frame` as tab `key`'s frame until ``takePicture(_:size:appearance:where:)`` or ``drop(_:)``.
    ///
    /// - Parameters:
    ///   - page: Where the frame's pixels go in its pane's content area: points, origin top-left, y down. Its size
    ///     is the frame's point size.
    ///   - pane: The content area's size now: a pane asks with it.
    @discardableResult
    public func hold(_ key: String, _ frame: CGImage, page: CGRect, pane: CGSize, appearance: NSAppearance.Name?) async -> Bool {
        guard page.width > 0, page.height > 0 else { return false }
        // The frame's file bytes, and the frame as a finished bitmap: the page released last is the likeliest shown next.
        let made = await Task.detached(priority: .utility) { frame.pageImageData().map { ($0, DecodedPictures.bitmap(of: frame)) } }.value
        // A frame larger than the whole ceiling could never be handed out: it is not kept.
        guard let (data, bitmap) = made, ready.fits(bitmap) else {
            drop(key)
            noteKeptPicture("refused")
            return false
        }
        heldFrames.insert(HibernationSnapshots.Picture(data: data, image: frame), for: key)
        holds += 1
        held[key] = Held(record: DormantRecord(kind: .agentChat, key: key, width: page.width, height: page.height,
                                               appearance: appearance?.rawValue, frameBytes: data.count),
                         page: page, pane: pane, serial: holds)
        ready.insert(bitmap, for: key)
        noteKeptPicture("kept")
        decodeWaiters.removeValue(forKey: key)?() // a pane that waited for the frame held before: this one is ready
        return true
    }

    /// The tab closed or showed its live page: its held frame goes.
    public func drop(_ key: String) {
        held[key] = nil
        heldFrames.remove(key)
        ready.remove(key)
    }

    /// The held frames kept decoded now, the bytes of their pixels, and how many are being read and decoded, for
    /// diagnostics and tests: never over ``readyLimits``.
    public var readyCounts: (count: Int, bytes: Int, reading: Int) { (ready.count, ready.bytes, decodes.count) }

    /// Returns once every read of a held frame started so far has ended (tests).
    func readAheadSettled() async {
        while let decode = decodes.values.first { await decode.value }
    }

    /// The held frames' count and bytes (on disk, and in memory while their files are written), for diagnostics and tests.
    public var heldFrameCounts: (count: Int, bytes: Int, memoryBytes: Int) {
        (held.count, heldFrames.totalBytes, heldFrames.memoryBytes)
    }

    /// Returns once every held frame's file write and deletion started so far is done (tests).
    func heldFramesSettled() async { await heldFrames.settled() }

    /// The save under way (``save(_:keeping:)``): the next one writes after it, so two saves never
    /// interleave their writes and removals.
    private var writing: Task<Void, Never>?

    /// Replaces the saved pages with `images` (by tab key), keeping the saved page of each key in `keeping`
    /// that `images` lacks: a pane on screen whose page has not painted yet keeps its last picture rather
    /// than losing it to a save that could not take a new one. Every other saved page goes, so the set stays
    /// the pages on screen (one per pane, at most ``maximumFiles`` read at launch).
    public func save(_ images: [String: NSImage], keeping: Set<String> = []) async {
        guard let directory else { return }
        // NSImage stays on the main actor; the encode and the writes run detached.
        var frames: [String: CGImage] = [:]
        for (key, image) in images where Self.isFileSafe(key) {
            guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil), image.size.width > 0 else { continue }
            let scale = max(1, min(3, Int((CGFloat(cgImage.width) / image.size.width).rounded())))
            frames[Self.fileName(key, scale: scale, ext: cgImage.pageImageExtension)] = cgImage
        }
        let kept = keeping.subtracting(images.keys), previous = writing
        let write = Task.detached(priority: .utility) {
            await previous?.value
            Self.write(frames.compactMapValues { $0.pageImageData() }, keeping: kept, to: directory)
        }
        writing = write
        await write.value
    }

    /// Every saved page in `directory`, decoded, with its point size, by tab key: for each key the first
    /// kind a save may have written (one at a time: a save replaces the set).
    private nonisolated static func readAll(in directory: URL, _ reader: LaunchFileReader) -> [String: Page] {
        let names = Set(((try? FileManager.checked.contentsOfDirectory(atPath: directory.path)) ?? []).sorted().prefix(maximumFiles))
        var pages: [String: Page] = [:]
        for (scale, ext) in [2, 1, 3].flatMap({ scale in ["png", "jpg"].map { (scale, $0) } }) {
            let suffix = "@\(scale)x.\(ext)"
            for name in names where name.hasSuffix(suffix) {
                let key = String(name.dropLast(suffix.count))
                guard pages[key] == nil, isFileSafe(key),
                      let page = reader.image(at: directory.appending(path: name), maximumBytes: maximumBytes) else { continue }
                pages[key] = Page(image: page, size: NSSize(width: CGFloat(page.width) / CGFloat(scale), height: CGFloat(page.height) / CGFloat(scale)))
            }
        }
        return pages
    }

    private nonisolated static func write(_ files: [String: Data], keeping: Set<String>, to directory: URL) {
        let manager = FileManager.checked
        try? manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        for old in (try? manager.contentsOfDirectory(atPath: directory.path)) ?? [] where files[old] == nil && !keeping.contains(key(ofFile: old)) {
            try? manager.removeItem(at: directory.appending(path: old))
        }
        for (name, data) in files {
            let url = directory.appending(path: name)
            // A chat that sat idle encodes the same picture again: the file already holds it, so nothing is written
            // (goal idle-gpu-disk: a save rewrote every shown chat's page while nothing changed).
            if unchanged(url, data) { continue }
            guard (try? data.blockingWrite(to: url, options: [.atomic])) != nil else { continue }
            try? manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }

    /// True when the file at `url` already holds `data` (same size, same bytes): its save is skipped.
    public nonisolated static func unchanged(_ url: URL, _ data: Data) -> Bool {
        guard let size = (try? FileManager.checked.attributesOfItem(atPath: url.path))?[.size] as? Int, size == data.count else { return false }
        return (try? Data(blockingContentsOf: url)) == data
    }

    private nonisolated static func fileName(_ key: String, scale: Int, ext: String) -> String { "\(key)@\(scale)x.\(ext)" }

    /// The tab key a saved page's file name holds (``fileName(_:scale:ext:)``; a file-safe key has no `@`).
    public nonisolated static func key(ofFile name: String) -> String { String(name.prefix { $0 != "@" }) }

    /// Where tab `key` of `machine` keeps its frame and saved page: the bare id on this Mac (the files a
    /// save before tabs had a machine wrote), else the id and a digest of the machine, so two machines'
    /// tabs of one id never show each other's page. Still a file-safe key (``isFileSafe(_:)``).
    public func slot(_ key: String, machine: String?) -> String {
        guard let machine, !machine.isEmpty, machine != localMachine() else { return key }
        let digest = machine.utf8.reduce(UInt64(0xcbf29ce484222325)) { ($0 ^ UInt64($1)) &* 0x100000001b3 }
        return key + "-m" + String(digest, radix: 16)
    }

    /// Tab keys are `tab_<hex>`; anything else never becomes a path.
    private nonisolated static func isFileSafe(_ key: String) -> Bool {
        !key.isEmpty && key.count <= 128 && key.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
    }
}

extension NSView {
    /// The light or dark look this pane's saved pages are taken in (``AgentPaneLaunchImages/take(_:size:appearance:)``).
    public var launchImageAppearance: NSAppearance.Name? {
        effectiveAppearance.bestMatch(from: [.aqua, .darkAqua])
    }
}
