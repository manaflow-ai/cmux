import AppKit
import CmuxNextHomeModel
public import CmuxNextSettings
public import CmuxNextWakeups
import ImageIO

/// The Chief's clipboard history for the + menu (`home.clipboardHistory`, on by default): what
/// the person copied recently, text and pictures, kept in memory only and never written to disk
/// or sent anywhere.
///
/// The pasteboard has no change notification, and cmux never polls, so the history reads the
/// general pasteboard only at event points: when cmux becomes the active app (what was copied in
/// another app before coming back) and when the + menu opens (what was copied in cmux). Every
/// pasteboard read runs off the main thread on ``BackgroundWork``'s `.system` lane so a slow
/// `pboard` daemon or lazy pasteboard provider can never stall the main thread (cmux#77182). A
/// read happens only when the pasteboard's `changeCount` moved; a copy made and replaced while
/// cmux stayed in the background is never seen. Off, nothing is read and the history is dropped at
/// the next event point.
///
/// One instance per app, made at the composition root (`HomeService.clipboardHistory`) and given to
/// each Home composer (``HomeNativeTranscriptView/clipboardHistory``); the app's own activation
/// observer (`HomeService.observeActivation`) calls ``appDidBecomeActive()``.
///
/// Pictures get a small thumbnail made off the main thread for the menu row; the row shows a
/// generic picture glyph until it is ready.
@MainActor
public final class HomeClipboardHistory {
    /// How long a `+` menu click waits for an off-main pasteboard read before opening with the
    /// entries already in memory (a hung pasteboard provider must not leave the button dead).
    static let defaultReadTimeout: Duration = .milliseconds(250)

    /// Whether the person allows the history (`home.clipboardHistory`); read at every event point.
    /// Off until the app wires the setting (fail closed).
    var isEnabled: () -> Bool = { false }
    private(set) var log = HomeClipboardLog()
    private let pasteboard: any HomeClipboardSource
    private let work: BackgroundWork
    private let readTimeout: Duration
    private let timeoutTimer: DemandTimer
    private var thumbnails: [Int: NSImage] = [:]
    /// The off-main pasteboard read currently running, if any (at most one at a time).
    private var activeRead: ActiveRead?
    /// Coalesced follow-up read requested while `activeRead` is running (`false` = foreground wins).
    private var pendingBackgroundRead: Bool?
    /// Callers awaiting the completion of the current/pending read (`+` menu clicks and tests).
    private var waiters: [Waiter] = []
    private var nextWaiterID: UInt64 = 1
    /// Bumped whenever the history is cleared (setting turned off) so an older in-flight read
    /// cannot re-populate a cleared or disabled log.
    private var generation = 0

    private struct ActiveRead {
        let backgroundRead: Bool
        let generation: Int
        let task: Task<Void, Never>
    }

    private struct Waiter {
        let id: UInt64
        let needsForeground: Bool
        let resume: @MainActor () -> Void
    }

    init(pasteboard: any HomeClipboardSource = HomeSystemClipboardSource(),
         work: BackgroundWork = BackgroundWork(),
         readTimeout: Duration = HomeClipboardHistory.defaultReadTimeout,
         clock: any Clock<Duration> = ContinuousClock()) {
        self.pasteboard = pasteboard
        self.work = work
        self.readTimeout = readTimeout
        timeoutTimer = DemandTimer(owner: "HomeClipboardHistory.readTimeout", clock: clock)
    }

    /// The app's history over the general pasteboard, on while `home.clipboardHistory` is (read at
    /// each event point). Nothing is read until the settings file has loaded: the empty snapshot
    /// holds the default, on.
    public convenience init(work: BackgroundWork = BackgroundWork(), settings: @escaping () -> SettingsController?) {
        self.init(work: work)
        isEnabled = {
            guard let settings = settings(), settings.loadCount > 0 else { return false }
            return settings.snapshot.homeClipboardHistory
        }
    }

    nonisolated deinit {
        timeoutTimer.cancel()
    }

    /// cmux became the active app: starts an off-main read of what was copied elsewhere, where
    /// macOS reads without asking. Returns immediately without touching `NSPasteboard` on main.
    public func appDidBecomeActive() { startReadIfAllowed(backgroundRead: true) }

    /// The newest `limit` copies, after reading the pasteboard off the main thread (the + menu is
    /// opening). Empty when off. Bounded by `readTimeout` so a hung pasteboard provider does not
    /// leave the + button unresponsive.
    func recent(_ limit: Int) async -> [HomeClipboardEntry] {
        guard isEnabled() else {
            clearIfNeeded()
            return []
        }
        await waitForRead(backgroundRead: false, timeout: readTimeout)
        return isEnabled() ? log.newest(limit) : []
    }

    /// A picture row's thumbnail, once made.
    func thumbnail(for entry: HomeClipboardEntry) -> NSImage? { thumbnails[entry.id] }

    /// Reads the pasteboard off the main thread when the setting allows it and it changed since
    /// the last read, awaiting completion. `backgroundRead` (an activation, not a click): skipped
    /// unless the system reads without asking, so no pasteboard-privacy prompt ever comes from
    /// switching to cmux.
    func recordIfAllowed(backgroundRead: Bool) async {
        await waitForRead(backgroundRead: backgroundRead, timeout: nil)
    }

    @discardableResult
    private func startReadIfAllowed(backgroundRead: Bool) -> Bool {
        guard isEnabled() else {
            clearIfNeeded()
            return false
        }
        if let active = activeRead {
            if let existing = pendingBackgroundRead {
                pendingBackgroundRead = existing && backgroundRead
            } else if !backgroundRead && active.backgroundRead {
                pendingBackgroundRead = false
            } else {
                pendingBackgroundRead = backgroundRead
            }
            return true
        }
        launchRead(backgroundRead: backgroundRead)
        return true
    }

    private func waitForRead(backgroundRead: Bool, timeout: Duration?) async {
        guard startReadIfAllowed(backgroundRead: backgroundRead) else { return }
        let waiterID = nextWaiterID
        nextWaiterID += 1
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            waiters.append(Waiter(id: waiterID, needsForeground: !backgroundRead, resume: { continuation.resume() }))
            if let timeout {
                timeoutTimer.schedule(after: timeout) { @MainActor [weak self] in
                    self?.resumeWaiters(upTo: waiterID)
                }
            }
        }
    }

    private func launchRead(backgroundRead: Bool) {
        let gen = generation
        let lastCount = log.lastChangeCount
        let readAtDefault = HomeTunables.clipboardReadAtDefaultAccess.value
        let source = pasteboard
        let work = work
        let priority: WorkPriority = backgroundRead ? .bestEffort : .userBlocking
        // task-owner: activeRead; one off-main pasteboard read at a time, cancelled on clear.
        let task = Task { [weak self] in
            let result = try? await work.run(priority, mayBlock: .system) {
                source.read(backgroundRead: backgroundRead, readAtDefaultAccess: readAtDefault, lastChangeCount: lastCount)
            }
            self?.finishRead(result, backgroundRead: backgroundRead, generation: gen)
        }
        activeRead = ActiveRead(backgroundRead: backgroundRead, generation: gen, task: task)
    }

    private func finishRead(_ result: HomeClipboardRead?, backgroundRead: Bool, generation gen: Int) {
        if activeRead?.generation == gen { activeRead = nil }
        if generation == gen, isEnabled(), case let .read(count, content)? = result {
            if log.record(content, changeCount: count) {
                let kept = Set(log.entries.map(\.id))
                thumbnails = thumbnails.filter { kept.contains($0.key) }
                if case let .image(data, _)? = content { makeThumbnail(id: count, data: data) }
            }
        } else if !isEnabled() {
            clearIfNeeded()
            return
        }

        if let pending = pendingBackgroundRead, isEnabled() {
            pendingBackgroundRead = nil
            if backgroundRead && !pending {
                // Foreground waiter(s) arrived while a background read was running; keep them until
                // the foreground read finishes, and resume any background-only waiters now.
                resumeWaiters(matching: { !$0.needsForeground })
                launchRead(backgroundRead: false)
                return
            }
            resumeWaiters(matching: { _ in true })
            launchRead(backgroundRead: pending)
            return
        }
        resumeWaiters(matching: { _ in true })
    }

    private func clearIfNeeded() {
        generation += 1
        activeRead?.task.cancel()
        activeRead = nil
        pendingBackgroundRead = nil
        if !log.entries.isEmpty || log.lastChangeCount != nil {
            log.clear()
            thumbnails.removeAll()
        }
        resumeWaiters(matching: { _ in true })
    }

    private func resumeWaiters(upTo maxID: UInt64) {
        resumeWaiters(matching: { $0.id <= maxID })
    }

    private func resumeWaiters(matching predicate: (Waiter) -> Bool) {
        guard !waiters.isEmpty else { return }
        var toResume: [Waiter] = []
        var remaining: [Waiter] = []
        for waiter in waiters {
            if predicate(waiter) { toResume.append(waiter) } else { remaining.append(waiter) }
        }
        waiters = remaining
        if waiters.isEmpty { timeoutTimer.cancel() }
        for waiter in toResume { waiter.resume() }
    }

    /// Side of a row's thumbnail in points (a menu row's image).
    static let thumbnailSide: CGFloat = 32

    private func makeThumbnail(id: Int, data: Data) {
        let pixels = Int(Self.thumbnailSide * 2)
        // task-owner: one decode per copied picture; the result is dropped if the entry has gone.
        Task.detached(priority: .utility) { [weak self] in
            guard let image = Self.thumbnailImage(data, maxPixels: pixels) else { return }
            await self?.keepThumbnail(image, id: id)
        }
    }

    /// Keeps a decoded thumbnail while its entry is still in the history (one small NSImage).
    private func keepThumbnail(_ image: CGImage, id: Int) {
        guard log.entries.contains(where: { $0.id == id }) else { return }
        let scale = Self.thumbnailSide / CGFloat(max(max(image.width, image.height), 1))
        thumbnails[id] = NSImage(cgImage: image, size: NSSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale))
    }

    /// A downscaled decode (ImageIO's thumbnail path: it never decodes the full picture).
    nonisolated private static func thumbnailImage(_ data: Data, maxPixels: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}

/// The outcome of one off-main pasteboard check for ``HomeClipboardHistory``.
nonisolated enum HomeClipboardRead: Sendable, Equatable {
    /// Skipped because an activation read would prompt under macOS pasteboard privacy.
    case blockedByPrivacy
    /// Pasteboard `changeCount` did not move since `lastChangeCount`.
    case unchanged
    /// Pasteboard moved to `changeCount`; `content` is nil when the copy is filtered out.
    case read(changeCount: Int, content: HomeClipboardContent?)
}

/// The pasteboard the history reads off the main thread: the general pasteboard in the app, a fake in tests.
nonisolated protocol HomeClipboardSource: Sendable {
    /// Runs on a background blocking lane (never the main thread).
    func read(backgroundRead: Bool, readAtDefaultAccess: Bool, lastChangeCount: Int?) -> HomeClipboardRead
}

/// Reads the system pasteboard by name off the main thread (`NSPasteboard(name:)`).
nonisolated struct HomeSystemClipboardSource: HomeClipboardSource {
    let name: NSPasteboard.Name

    init(name: NSPasteboard.Name = .general) {
        self.name = name
    }

    func read(backgroundRead: Bool, readAtDefaultAccess: Bool, lastChangeCount: Int?) -> HomeClipboardRead {
        let pasteboard = NSPasteboard(name: name)
        if backgroundRead, !Self.readsWithoutAsking(pasteboard, defaultReads: readAtDefaultAccess) {
            return .blockedByPrivacy
        }
        let count = pasteboard.changeCount
        guard count != lastChangeCount else { return .unchanged }
        return .read(changeCount: count, content: HomeClipboardLog.content(of: pasteboard))
    }

    private static func readsWithoutAsking(_ pasteboard: NSPasteboard, defaultReads: Bool) -> Bool {
        let access: HomeClipboardAccess
        if #available(macOS 15.4, *) {
            switch pasteboard.accessBehavior {
            case .alwaysAllow: access = .alwaysAllow
            case .default: access = .default
            default: access = .alwaysDeny
            }
        } else {
            access = .noPrivacy
        }
        return access.readsWithoutAsking(defaultReads: defaultReads)
    }
}

/// When an activation may read the pasteboard. Before macOS 15.4 there is no pasteboard privacy:
/// always. From 15.4 on, `.default` is the prompting behavior ("ask on programmatic access",
/// NSPasteboard.h) once Apple enforces it, so only `.alwaysAllow` (the person allowed cmux) reads
/// without asking, unless the Debug Settings tunable `home.clipboardHistory.readAtDefaultAccess`
/// also lets `.default` read (dogfood on systems that do not enforce it yet). `.alwaysDeny` and
/// any behavior a later SDK adds never read at activation.
nonisolated enum HomeClipboardAccess: Sendable, Equatable {
    case noPrivacy, alwaysAllow, `default`, alwaysDeny

    func readsWithoutAsking(defaultReads: Bool) -> Bool {
        switch self {
        case .noPrivacy, .alwaysAllow: true
        case .default: defaultReads
        case .alwaysDeny: false
        }
    }
}
