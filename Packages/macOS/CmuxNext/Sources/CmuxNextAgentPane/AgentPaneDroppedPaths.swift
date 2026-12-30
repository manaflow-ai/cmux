public import AppKit
import CmuxNextWakeups

/// Where the files of the person's last native drop on a chat page, or paste into it, are on this
/// Mac. WebKit gives the page a dropped or pasted file's name and bytes, never its path, and a
/// folder's bytes can't be read at all. The view records the file URLs the drop's or paste's
/// pasteboard holds as it hands the drop or paste to WebKit, and the page asks for them right after
/// (`chat.attach.dropped {kind, names}`): a chat on this Mac then sends a folder, or a file no
/// prompt block takes, as a link to where it is instead of a copy. Page script can make neither a
/// native drop nor a paste of files, so it can't fill this.
///
/// Each record answers once, within ``lifetime``, and only for the same files: as many as the page
/// names, with the same names in any order. Any other ask uses it up and answers nothing. The last
/// few records of a kind are kept (``heldLimit``), each dated by its gesture, so two fast drops or
/// pastes of files with the same names each get their own: the page says when it took its gesture
/// (`gestureAt`), and its ask takes the newest record made by then, never a later gesture's.
public final class AgentPaneDroppedPaths {
    /// Which gesture brought the files in. A drop's record and a paste's are kept apart, so one never
    /// answers for the other. `choose`: the person's pick in the page's file input (+ > Attach files,
    /// ``PageOpenPanel``): a chat on this Mac links the picked files where they are, as it does a
    /// Finder drop, instead of streaming a copy of each (a several-GB video took minutes and failed
    /// once the pick outlived the gesture's lifetime; Leo, 2026-10-31: "video attachments (big
    /// attachments?) still sucks"). `external`: files another app sent to the chat (the Send to
    /// cmux Chat service, an image opened with cmux or dropped on its Dock icon, ``hold(external:claimed:)``),
    /// which the page takes as a drop's (`chat.attach.external`).
    public nonisolated enum Kind: String, Sendable {
        case drop, paste, choose, external
    }

    /// How long after the drop or paste the page may ask: it asks as soon as it has read the files.
    public nonisolated static let lifetime: TimeInterval = 5

    struct Item {
        var url: URL
        var needsSnapshot: Bool
        var snapshot: AgentPaneRecordingSnapshot?
    }

    private struct Record {
        var items: [Item]
        var at: TimeInterval
        /// When the gesture happened, on the wall clock the page's `Date.now()` reads.
        var madeAt: TimeInterval
        var id: UUID
        var expiry: DemandTimer
    }

    /// The records of each kind, oldest first, at most ``heldLimit``.
    private var held: [Kind: [Record]] = [:]
    /// How many gestures of one kind may wait for their page's ask at once: far more than a person
    /// makes within a twin read or the page's other work.
    nonisolated static let heldLimit = 8
    /// What the last drop's or paste's pasteboard said about where its contents came from, for the
    /// page's `chat.attach.source` (``AgentPaneModel/attachSource(_:names:apps:)``): its file URLs,
    /// how many items it held, and the app it says wrote it. Kept apart from ``held``, since each
    /// record answers one ask.
    private var sourced: [Kind: (urls: [URL], items: Int, claimed: String?, at: TimeInterval, madeAt: TimeInterval)] = [:]
    /// The pane's focus for the person's drop (``AgentPaneView/onDropFocus``).
    var onDropFocus: (@MainActor () -> Void)?
    private let now: @MainActor () -> TimeInterval
    /// The Mac's own clock (seconds since 1970): what the page's `Date.now()` reads too, so a source
    /// record and the page's gesture can be put in order (``source(_:names:gestureAt:)``).
    private let wall: @MainActor () -> TimeInterval
    /// How far the page's gesture time may read before its record's: the page reads the same clock
    /// (`Date.now()`) after the record was made, cut to whole milliseconds, so it is at most that much
    /// earlier. No more: an older gesture's late ask a few milliseconds before a newer record of its
    /// kind must not take it.
    nonisolated static let gestureSlack: TimeInterval = 0.001
    /// Exact copies of the person's recording drops, never their parent folders. These remain
    /// usable by this pane's existing file open/drag actions after the preview path disappears.
    private(set) var retainedPaths: [String] = []
    /// The files and folders this pane handed the page from the person's own drop, paste or
    /// pick, newest last, bounded to ``linkedLimit``: a new chat's first send to Cloud may carry these
    /// to the machine (``AgentPaneModel/cloudCarriedFiles(_:)``). Page script can't add one.
    private(set) var linkedFiles: [String] = []
    /// Far past any one drop (a batch of a thousand files keeps every one); paths only, no handles.
    nonisolated static let linkedLimit = 4096
    /// Invalidates async drop work when the pane switches to a different chat.
    private(set) var generation = UUID()
    /// Files another app sent to this chat that the page has not taken yet (`chat.attach.external`),
    /// oldest first, with the app they came from. Unlike a drop's record it has no lifetime: a new
    /// chat's page may still be loading when they arrive. Only the App puts files here, never the page.
    private var external: (urls: [URL], claimed: String?)?

    public init(now: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                wall: @escaping @MainActor () -> TimeInterval = { Date().timeIntervalSince1970 }) {
        self.now = now
        self.wall = wall
    }

    /// Records the file URLs a drop or paste brought in, after the last ones of that kind; none
    /// records a gesture with no files, which answers nothing. Finder may put a file reference URL
    /// (`file:///.file/id=…`) on the pasteboard: it is kept as the file's path. `madeAt` (seconds
    /// since 1970): when the gesture happened, for one recorded after its page took it (a Chromium
    /// drop: the drag's entry); now otherwise.
    public func stash(_ urls: [URL], kind: Kind, madeAt: TimeInterval? = nil) {
        let paths = urls.map { url in (url as NSURL).isFileReferenceURL() ? (url as NSURL).filePathURL ?? url : url }
        // A preview's file of any size is pinned: its copy is a clone, never read into memory.
        let items = paths.map { url -> Item in
            let needsSnapshot = AgentPaneRecordingSnapshot.needsSnapshot(url)
            return Item(url: url, needsSnapshot: needsSnapshot, snapshot: needsSnapshot ? AgentPaneRecordingSnapshot.pin(url) : nil)
        }
        let id = UUID(), expiry = DemandTimer(owner: "agent-pane.droppedPaths.expiry")
        var records = held[kind] ?? []
        records.append(Record(items: items, at: now(), madeAt: madeAt ?? wall(), id: id, expiry: expiry))
        while records.count > Self.heldLimit { records.removeFirst().expiry.cancel() }
        held[kind] = records
        expiry.schedule(after: .seconds(Self.lifetime)) { @MainActor [weak self] in
            self?.held[kind]?.removeAll { $0.id == id }
        }
    }

    /// Records what a drop's or paste's pasteboard said, with its file URLs and its item count:
    /// where its contents came from, as only the person's own drop or paste can say
    /// (``source(_:names:)``). One with no files and no claim says nothing, and clears the record.
    /// `madeAt` (seconds since 1970): when the gesture happened, for one recorded after its page took
    /// it (a Chromium drop, reported by the page's drop message: the drag's entry); now otherwise.
    public func stashSource(_ urls: [URL], items: Int, claimed: String?, kind: Kind, madeAt: TimeInterval? = nil) {
        let paths = urls.map { url in (url as NSURL).isFileReferenceURL() ? (url as NSURL).filePathURL ?? url : url }
        sourced[kind] = paths.isEmpty && claimed == nil ? nil : (paths, max(items, paths.count), claimed, now(), madeAt ?? wall())
    }

    /// What the last drop or paste of `kind` said, for the files `names` names, within ``lifetime``:
    /// the file URLs among them, and its claim. Only an ask for that gesture's own files answers,
    /// and uses the record up: no more files than the pasteboard held items, and every file URL it
    /// held named (a drop of files and pictures names both). Any other ask answers nothing and
    /// leaves the record for the page's own ask. `gestureAt` (the page's clock when it took the
    /// gesture, seconds since 1970): an ask for a gesture taken before the record was made is for an
    /// older gesture, one that reached the host late, so it answers nothing and leaves the newer
    /// gesture its record. Nil (an older page) skips that check.
    func source(_ kind: Kind, names: [String], gestureAt: TimeInterval? = nil) -> (urls: [URL], claimed: String?)? {
        guard let record = sourced[kind] else { return nil }
        if let gestureAt, gestureAt + Self.gestureSlack < record.madeAt { return nil }
        guard now() - record.at <= Self.lifetime else {
            sourced[kind] = nil
            return nil
        }
        guard !names.isEmpty, names.count <= record.items else { return nil }
        var left = record.urls
        var picked: [URL] = []
        for name in names {
            guard let index = left.firstIndex(where: { Self.named($0, name) }) else { continue }
            picked.append(left.remove(at: index))
        }
        guard left.isEmpty else { return nil }
        sourced[kind] = nil
        return (picked, record.claimed)
    }

    /// The recorded URLs of `kind` for the files `names` names (WebKit's `File.name`, the URL's last
    /// component), in the order of `names`; nil when there are none, they are older than
    /// ``lifetime``, or they are other files. Either way the record is used up. `gestureAt` (the
    /// page's clock when it took the gesture, seconds since 1970): the newest record made by then
    /// answers, so a late ask never takes a newer gesture's files and leaves that gesture its own.
    /// Nil (an older page): the newest record, and the older ones go with it.
    public func take(_ kind: Kind, names: [String], gestureAt: TimeInterval? = nil) -> [URL]? {
        guard let items = takeItems(kind, names: names, gestureAt: gestureAt), !items.contains(where: \.needsSnapshot) else { return nil }
        return items.map(\.url)
    }

    /// The same one-shot record with the pinned recording bytes for the model's local upload.
    func takeItemsWithID(_ kind: Kind, names: [String], gestureAt: TimeInterval? = nil) -> (id: UUID, items: [Item])? {
        guard var records = held[kind] else { return nil }
        let record: Record
        if let gestureAt {
            guard let index = records.lastIndex(where: { $0.madeAt <= gestureAt + Self.gestureSlack }) else { return nil }
            record = records.remove(at: index)
        } else {
            // An older page: the newest record only, and none older is left for a later ask.
            guard let newest = records.popLast() else { return nil }
            record = newest
            records.forEach { $0.expiry.cancel() }
            records.removeAll()
        }
        held[kind] = records.isEmpty ? nil : records
        record.expiry.cancel()
        guard now() - record.at <= Self.lifetime, record.items.count == names.count else { return nil }
        // WebKit hands the page the pasteboard's files in its order: a folder and a zip of the same
        // name (both `name.zip` to the page) stay apart.
        if zip(record.items, names).allSatisfy({ Self.named($0.0.url, $0.1) }) { return (record.id, record.items) }
        var left = record.items
        var picked: [Item] = []
        for name in names {
            guard let index = left.firstIndex(where: { Self.named($0.url, name) }) else { return nil }
            picked.append(left.remove(at: index))
        }
        return (record.id, picked)
    }

    /// The one-shot native record without exposing its identity to older callers.
    func takeItems(_ kind: Kind, names: [String], gestureAt: TimeInterval? = nil) -> [Item]? {
        takeItemsWithID(kind, names: names, gestureAt: gestureAt)?.items
    }

    /// The window event that hands the page a native drop's files with the drop itself
    /// (webviews composer/dropPush.ts). Leo, 2026-11-18: "you can just send it instantly. Like, stop
    /// blocking."
    nonisolated static let pushEvent = "cmux-files-dropped"
    /// What a token the page may name to have a pushed drop's file put on the chat's machine starts
    /// with (``takePut(_:name:)``): `chat.upload.begin` with it as its `batchToken`.
    nonisolated static let putTokenPrefix = "drop-"
    /// Pushed files of a chat on another machine the page may still ask to have put there, by token,
    /// oldest first; bounded to ``linkedLimit``. Only this pane's own native drop adds one.
    private var putTokens: [(token: String, url: URL)] = []
    /// The puts under way, by token: the tile's x cancels one (`chat.upload.cancel`).
    var puts: [String: Task<Void, Never>] = [:]

    /// The last native drop's files for the page, pushed with the drop (``pushScript(_:)``):
    /// `{local, items: [{path, folder, token?}]}`. `local`: the chat runs on this Mac, so each file
    /// links where it is (and goes in ``linkedFiles``); otherwise each item has a token the page may
    /// name once to have the host put that file on the chat's machine from its path. Nil when there
    /// is no drop record or it holds a recording preview, whose copy only the page's ask
    /// (`chat.attach.dropped`) makes. Reads no file: whether an item is a folder is its URL's
    /// trailing slash (Finder's), and the page also knows WebKit's `<name>.zip` for one.
    func pushed(local: Bool, kind: Kind = .drop) -> [String: Any]? {
        // Keep the record available for the base `chat.attach.dropped` fallback. The page consumes
        // a pushed remote token separately, and a local chat uses the base gestureAt lookup.
        guard let record = held[kind]?.last, !record.items.isEmpty, !record.items.contains(where: \.needsSnapshot) else { return nil }
        let items = record.items.map { item -> [String: Any] in
            var entry: [String: Any] = ["path": item.url.path, "folder": item.url.hasDirectoryPath]
            // A directory cannot be streamed by AgentPaneDroppedFileReader. Leave its token
            // absent so the page keeps the WebKit folder/zip bridge fallback for remote chats.
            if !local && !item.url.hasDirectoryPath {
                let token = Self.putTokenPrefix + UUID().uuidString
                putTokens.append((token, item.url))
                entry["token"] = token
            }
            return entry
        }
        if putTokens.count > Self.linkedLimit { putTokens.removeFirst(putTokens.count - Self.linkedLimit) }
        if local { linked(record.items.map(\.url.path)) }
        return ["local": local, "id": record.id.uuidString, "items": items]
    }

    /// The file of pushed token `token`, once, when the page names it `name`; nil otherwise.
    func takePut(_ token: String, name: String) -> URL? {
        guard let index = putTokens.firstIndex(where: { $0.token == token }) else { return nil }
        let url = putTokens.remove(at: index).url
        return Self.named(url, name) ? url : nil
    }

    /// Whether `token` is one ``pushed(local:)`` makes (a `chat.upload.begin` or cancel naming it is a put's).
    nonisolated static func isPutToken(_ token: String) -> Bool {
        token.hasPrefix(putTokenPrefix)
    }

    /// The script that hands the page `payload` (``pushed(local:)``) as a window event.
    nonisolated static func pushScript(_ payload: [String: Any]) -> String? {
        guard JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else { return nil }
        return "window.dispatchEvent(new CustomEvent('\(pushEvent)', {detail: \(json)}));"
    }

    /// Holds files another app sent to this chat for the page to take (``takeExternal()``), after any
    /// it has not taken yet. `claimed`: the bundle id of the app they came from, when known; a file's
    /// own metadata (a screenshot's) still says first.
    public func hold(external urls: [URL], claimed: String?) {
        guard !urls.isEmpty else { return }
        external = ((external?.urls ?? []) + urls, claimed ?? external?.claimed)
    }

    /// Whether files ``hold(external:claimed:)`` held are still untaken.
    var holdsExternal: Bool { external != nil }

    /// The files ``hold(external:claimed:)`` holds, once.
    func takeExternal() -> (urls: [URL], claimed: String?)? {
        defer { external = nil }
        return external
    }

    /// Remembers only the trusted local upload owner's returned files, bounded to this pane's
    /// newest hundred copies. No parent directory becomes an allowed root.
    func retain(_ paths: [String]) {
        for path in paths {
            retainedPaths.removeAll { $0 == path }
            retainedPaths.append(path)
        }
        if retainedPaths.count > 100 { retainedPaths.removeFirst(retainedPaths.count - 100) }
    }

    /// Records files handed to the page as link items, keeping the newest ``linkedLimit``.
    func linked(_ paths: [String]) {
        let fresh = Set(paths)
        linkedFiles.removeAll { fresh.contains($0) }
        linkedFiles.append(contentsOf: paths)
        if linkedFiles.count > Self.linkedLimit { linkedFiles.removeFirst(linkedFiles.count - Self.linkedLimit) }
    }

    /// A pane can move between chat sessions. Clear pending drops as well as already-retained
    /// copies so the next chat cannot consume or open the prior chat's recording.
    func clearForSessionChange() {
        generation = UUID()
        held.values.joined().forEach { $0.expiry.cancel() }
        held.removeAll()
        sourced.removeAll()
        external = nil
        putTokens.removeAll()
        puts.values.forEach { $0.cancel() }
        puts.removeAll()
        retainedPaths.removeAll()
        linkedFiles.removeAll()
    }

    /// Whether WebKit names the file at `url` `name`. String equality is canonical: a name WebKit
    /// and the file system hold in different Unicode forms (é as one scalar or two) is the same
    /// name. WebKit names a folder (or a package such as an `.app`) `<name>.zip` with type
    /// `application/zip`, the archive it would make of it (FileCocoa.mm's replaced file), so that
    /// name is the folder's too.
    private static func named(_ url: URL, _ name: String) -> Bool {
        let last = url.lastPathComponent
        return name == last || name == last + ".zip"
    }

    /// A name the page may ask for: one a folder holds (``AgentPaneUpload/isFileName(_:)``), a dot
    /// file or folder (`.github`, `.env`) too, since it is only compared with the dropped files'.
    nonisolated static func isAskedName(_ name: String) -> Bool {
        AgentPaneUpload.isFileName(name.hasPrefix(".") ? String(name.dropFirst()) : name)
    }

    /// The file URLs `pasteboard` holds (Finder's copied or dragged files and folders); none for text
    /// or a picture. Checks `types` first so text and screenshot pastes never materialize URL objects
    /// on the main thread, and resolves file reference URLs once here.
    public static func fileURLs(on pasteboard: NSPasteboard) -> [URL] {
        guard pasteboard.types?.contains(.fileURL) == true else { return [] }
        let raw = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        return raw.map { url in (url as NSURL).isFileReferenceURL() ? (url as NSURL).filePathURL ?? url : url }
    }

    /// Extracts lines starting with `/` from plain text without allocating Strings for non-path lines.
    public nonisolated static func absolutePaths(in text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        var out: [String] = []
        var i = text.startIndex
        while i < text.endIndex {
            var end = i
            while end < text.endIndex, !text[end].isNewline { end = text.index(after: end) }
            if i < end, text[i] == "/" { out.append(String(text[i..<end])) }
            i = end < text.endIndex ? text.index(after: end) : text.endIndex
        }
        return out
    }
}
