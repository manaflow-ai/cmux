public import AppKit
import CmuxNextCompat
import CmuxNextWakeups
public import CmuxNextControl
public import CmuxNextSettings
public import Foundation
import os
import UniformTypeIdentifiers

/// The one route that puts files from another app into an agent chat's composer as an unsent draft
/// (Leo, 2026-11-08, ask-a862e90c70: "holy f***. those NEED to be written down and FIXED and
/// IMPROVED", on a screenshot that could not reach a chat from another app). Its doors: an image
/// opened with cmux or dropped on its Dock icon, the Send to cmux Chat service, and later a capture
/// shortcut and the Share menu; the App's `ExternalOpenController.attachToChat(_:from:)` brings them
/// all here, with the chat that takes them.
///
/// The files go to the chat the App names (the window's focused agent chat, else the one focused most
/// recently there), else a new agent chat it opens; that chat's tab comes forward and its composer
/// takes the keyboard. `chat.composer.get` reads back what the composer of the chat that last took
/// files holds.
@MainActor
public final class AgentPaneExternalAttach {
    private static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "agent-pane.external-attach")
    /// The chat that last took files: `chat.composer.get` reads it back.
    private weak var last: AgentPaneView?
    /// The exact files in the last delivered batch. Capture attribution matches its own URL rather
    /// than borrowing this route's older composer destination.
    private var lastAttachedURLs: Set<URL> = []
    /// When ``last`` took its files (wall clock): `chat.composer.get`'s `attached_at_ms`, so a probe
    /// times a door from the app's own stamp rather than from how often it reads the composer.
    private var lastAttachedAt: Date?
    /// Files waiting for the new chat opened for them: more that come meanwhile join them, rather
    /// than open a second chat. One older than ``openingLimit`` is a chat that never came. `attempt`
    /// names the chat opened for them.
    private var opening: (urls: [URL], claimed: String?, since: ContinuousClock.Instant, attempt: Int)?
    /// Files whose chat never came or was not made: they go with the next files, never dropped.
    private var stranded: (urls: [URL], claimed: String?)?
    private var attempts = 0
    public nonisolated static let openingLimit: Duration = .seconds(10)
    private let now: () -> ContinuousClock.Instant
<<<<<<< Updated upstream
    private let clock: any Clock<Duration>

    /// How the App sends stranded files again (`ExternalOpenController.attachToChat(_:from:)`), so they
    /// take the whole route again: a chat made since then takes them, else a new one opens. Without it
    /// they wait for the next files. Before, the open door's image on a cold launch whose new chat was
    /// not made reached the composer only with the next door's file (screenshot-into-chat "late",
    /// "held: 1 stranded" on two of three runners with Nightly 59518be6c8a5).
    public var retry: (@MainActor (_ urls: [URL], _ claimed: String?) -> Void)?
    /// How many times stranded files go again (``retry``): after 0.5, 1, 2 and 4 s (``retrySpacing``),
    /// 7.5 s in all, under the 15 s a person waits for an image to show. Files stranded after the last
    /// one wait for the next files.
    public nonisolated static let retryLimit = 4
    private static let retrySpacing = Backoff(initial: .milliseconds(500), maximum: .seconds(4), multiplier: 2, jitter: 0)
    private var spacing = AgentPaneExternalAttach.retrySpacing, retrying = false
    private var retryTask: Task<Void, Never>?

    public init() { now = { .now }; clock = ContinuousClock() }
=======

    public init() { now = { .now } }
>>>>>>> Stashed changes

    /// The files of routes the App parked before they reached this route, and why the oldest waits
    /// (no window, no pane, Home shown): `chat.composer.get`'s `waiting.parked` and `parked_why`.
    private var parkedFiles = 0, parkedWhy: String?

    /// The App parked a route of `files` files, logged with `why`; nil: it ran its parked routes.
    public func parked(files: Int?, why: String = "") {
        guard let files else { return (parkedFiles, parkedWhy) = (0, nil) }
        parkedFiles += files
        if parkedWhy == nil { parkedWhy = why }
        Self.logger.info("external open parked (\(why, privacy: .public)); \(self.parkedFiles, privacy: .public) file(s) wait")
    }

    /// A test's clock, for files that waited past ``openingLimit``.
<<<<<<< Updated upstream
    init(now: @escaping () -> ContinuousClock.Instant, clock: any Clock<Duration> = ContinuousClock()) {
        self.now = now
        self.clock = clock
    }
=======
    init(now: @escaping () -> ContinuousClock.Instant) { self.now = now }
>>>>>>> Stashed changes

    /// Puts `urls` into `target`'s composer, or, with no target, a new chat's: `openChat` opens one
    /// and calls back with its page once it is made (nil when it is not), answering false when it
    /// could not start one. `show` brings a chat's tab forward. `claimed`: the bundle id of the app
    /// the files came from, when known. Files an earlier chat never took go with these.
    public func attach(_ urls: [URL], claimed: String?, target: AgentPaneView?,
                       openChat: (@escaping @MainActor (AgentPaneView?) -> Void) -> Bool,
                       show: @escaping @MainActor (AgentPaneView) -> Void) {
        guard !urls.isEmpty else { return }
<<<<<<< Updated upstream
        // Files a person sent get the retries anew; a retry's own attach keeps counting them.
        if !retrying { spacing.reset() }
=======
>>>>>>> Stashed changes
        if let waiting = opening {
            if now() - waiting.since < Self.openingLimit {
                opening = (waiting.urls + urls, waiting.claimed ?? claimed, waiting.since, waiting.attempt)
                return
            }
            Self.logger.error("external attach: no chat came within \(Self.openingLimit, privacy: .public) for \(waiting.urls.count, privacy: .public) file(s); they go with the next")
            strand(waiting.urls, claimed: waiting.claimed)
            opening = nil
        }
        let kept = stranded
        stranded = nil
<<<<<<< Updated upstream
        retryTask?.cancel()
        retryTask = nil
=======
>>>>>>> Stashed changes
        let urls = (kept?.urls ?? []) + urls, claimed = kept?.claimed ?? claimed
        if let target { return deliver(urls, claimed: claimed, to: target, show: show) }
        attempts += 1
        let attempt = attempts
        opening = (urls, claimed, now(), attempt)
        let started = openChat { [weak self] view in
            // A chat opened for files that have since gone with a later chat takes none.
            guard let self, let waiting = opening, waiting.attempt == attempt else { return }
            opening = nil
            guard let view else {
                Self.logger.error("external attach: the new chat was not made; \(waiting.urls.count, privacy: .public) file(s) go with the next")
                return strand(waiting.urls, claimed: waiting.claimed)
            }
            deliver(waiting.urls, claimed: waiting.claimed, to: view, show: show)
        }
        if !started, opening?.attempt == attempt {
            opening = nil
            Self.logger.error("external attach: no chat could open; \(urls.count, privacy: .public) file(s) go with the next")
            strand(urls, claimed: claimed)
        }
    }

    private func strand(_ urls: [URL], claimed: String?) {
        stranded = ((stranded?.urls ?? []) + urls, stranded?.claimed ?? claimed)
<<<<<<< Updated upstream
        retryStranded()
    }

    /// Sends the stranded files again through ``retry`` after the next wait of ``retrySpacing``, one
    /// wait at a time, at most ``retryLimit`` times. Files that go with later ones first cancel it.
    private func retryStranded() {
        guard retry != nil, retryTask == nil, spacing.attempt < Self.retryLimit else { return }
        let wait = spacing // waits this attempt's delay; the route's own spacing moves to the next
        _ = spacing.next()
        // task-owner: this route; one wait at a time, cancelled when later files carry the stranded ones
        retryTask = Task { [weak self, clock, wait] in
            var wait = wait
            do { try await wait.wait(owner: "agent-pane.external-attach.stranded", clock: clock) } catch { return } // concurrency-allow: Backoff.wait after a chat that was not made, cancelled by later files
            guard let self else { return }
            retryTask = nil
            guard let kept = stranded, let retry else { return }
            stranded = nil
            Self.logger.info("external attach: \(kept.urls.count, privacy: .public) stranded file(s) go again (retry \(self.spacing.attempt, privacy: .public) of \(Self.retryLimit, privacy: .public))")
            retrying = true
            defer { retrying = false }
            retry(kept.urls, kept.claimed)
        }
=======
>>>>>>> Stashed changes
    }

    /// Whether files wait for a new chat (``attach(_:claimed:target:openChat:show:)``).
    var waitsForChat: Bool { opening != nil }

    /// The session that synchronously received `url`, if it did. A queued or failed attach, and an
    /// unrelated delivery that replaced the batch, return nil without changing composer history.
    func session(for url: URL) -> String? {
        guard opening == nil, lastAttachedURLs.contains(url) else { return nil }
        return last?.model.sessionId
    }

    /// The files waiting for a chat (one opening, or the next files'), oldest first.
    var waitingFiles: [URL] { (stranded?.urls ?? []) + (opening?.urls ?? []) }

    private func deliver(_ urls: [URL], claimed: String?, to view: AgentPaneView, show: @MainActor (AgentPaneView) -> Void) {
        last = view
        lastAttachedAt = Date()
        lastAttachedURLs = Set(urls)
        show(view)
        view.attachExternal(urls, claimed: claimed)
        view.focusComposer()
    }

    /// `chat.composer.get`: what the composer holds of the chat that last took files from another
    /// app, else of `focused`: `{session, attachments: [{name, mimeType, bytes, source}], text}`,
    /// `session` null for a chat not started yet, and all empty without a chat. The chat that last
    /// took files also answers `attached_at_ms`: the Unix ms its composer took them.
    public func composerState(focused: AgentPaneView?) async -> JSONValue {
        let state: JSONValue
        if let last {
            let attachedAt = lastAttachedAt
            state = Self.stamped(await last.composerReadback(), attachedAt: attachedAt)
        } else if let focused {
            state = await focused.composerReadback()
        } else {
            state = Self.noComposer
        }
        return Self.with(state, waiting: waiting)
    }

    /// Where files that have not reached a composer wait, so a late file names its place: `parked`
    /// (and `parked_why`) in the App before this route, `opening` for a new chat whose tab the store
    /// has not answered (`opening_ms`, how long), `stranded` for the next files to carry.
    var waiting: JSONValue {
        let age = opening.map { waiting -> Double in
            let elapsed = (now() - waiting.since).components
            return Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds / 1_000_000_000_000_000)
        }
        return .object([
            "parked": .number(Double(parkedFiles)), "parked_why": parkedWhy.map { .string($0) } ?? .null,
            "opening": .number(Double(opening?.urls.count ?? 0)), "opening_ms": age.map { .number($0) } ?? .null,
            "stranded": .number(Double(stranded?.urls.count ?? 0)),
        ])
    }

    /// `state` with `waiting` added, unchanged when it is not an object.
    nonisolated static func with(_ state: JSONValue, waiting: JSONValue) -> JSONValue {
        guard case .object(var fields) = state else { return state }
        fields["waiting"] = waiting
        return .object(fields)
    }

    /// `state` with `attached_at_ms` (Unix ms of `attachedAt`) added, unchanged without a stamp or an object.
    public nonisolated static func stamped(_ state: JSONValue, attachedAt: Date?) -> JSONValue {
        guard let attachedAt, case .object(var fields) = state else { return state }
        fields["attached_at_ms"] = .number((attachedAt.timeIntervalSince1970 * 1000).rounded())
        return .object(fields)
    }

    public nonisolated static let noComposer: JSONValue = .object(["session": .null, "attachments": .array([]), "text": .string("")])

    /// The control method (`cmux app call chat.composer.get '{}'`), for tests and probes. `focused`:
    /// the window's focused agent chat.
    public func controlMethods(focused: @escaping @MainActor () -> AgentPaneView?) -> [ControlMethod] {
        [.async("chat.composer.get") { [weak self] _ in
            await self?.composerState(focused: focused()) ?? Self.noComposer
        }]
    }
}

extension AgentPaneDroppedPaths {
    /// Whether a file of extension `ext` is a picture (PNG, JPEG, HEIC, TIFF, GIF and the rest).
    public nonisolated static func isImage(_ ext: String) -> Bool {
        !ext.isEmpty && UTType(filenameExtension: ext.lowercased())?.conforms(to: .image) == true
    }

    /// Send to cmux Chat's pictures: the image files among `paths` (what Finder selected), else none.
    public nonisolated static func imageFiles(_ paths: [String]) -> [URL] {
        paths.map { URL(fileURLWithPath: $0) }.filter { isImage($0.pathExtension) }
    }

    /// A picture's bytes on `pasteboard` (another app's selection) and the extension its file takes:
    /// PNG first, else TIFF (the page converts TIFF as it does a pasted one).
    public static func imageData(on pasteboard: NSPasteboard) -> (data: Data, ext: String)? {
        if let png = pasteboard.data(forType: .png), !png.isEmpty { return (png, "png") }
        if let tiff = pasteboard.data(forType: .tiff), !tiff.isEmpty { return (tiff, "tiff") }
        return nil
    }

    /// Keeps a picture's bytes as `Image.<ext>` in a fresh folder under Chat Uploads (``ChatUploadFolders``,
    /// whose expiry covers it), off the main actor; nil when it can't be written.
    public nonisolated static func save(_ data: Data, ext: String, in folders: ChatUploadFolders) async -> URL? {
        let folder = folders.freshUpload(session: nil)
        return await Task.detached(priority: .userInitiated) { () -> URL? in
            let file = folder.appending(path: "Image.\(ext)")
            do {
                try FileManager.checked.createDirectory(at: folder, withIntermediateDirectories: true)
                try data.blockingWrite(to: file, options: .atomic)
                return file
            } catch {
                return nil
            }
        }.value
    }
}
