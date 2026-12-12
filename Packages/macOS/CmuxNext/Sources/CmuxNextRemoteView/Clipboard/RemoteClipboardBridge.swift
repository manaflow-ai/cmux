public import AppKit
import CmuxNextCompat
import CmuxNextWakeups
import ImageIO
import os

/// The transport's clipboard channel (caps `clipboard.text` and `clipboard.media`): the Rust core
/// behind it decides what goes out and what arrives; this is only the two ends.
public nonisolated protocol RemoteClipboardChannel: AnyObject, Sendable {
    /// The host's clipboard items (text, image or files), each complete. Finishes with the session.
    func clipboardItems() -> AsyncStream<RemoteClipboardItem>
    /// Whether the host takes images and files too (welcome listed `clipboard.media`).
    var clipboardCarriesMedia: Bool { get }
    /// The viewer's clipboard now holds `item` (queued for the host, or dropped when it has it).
    func offerClipboard(_ item: RemoteClipboardItem)
}

/// The pasteboard the bridge reads and writes off the main thread (`NSPasteboard.general`; a fake in tests).
public nonisolated protocol RemoteClipboardPasteboard: AnyObject, Sendable {
    var changeCount: Int { get }
    func text() -> String?
    /// The file URLs a copy of files names (Finder), in order; empty for any other copy.
    func fileURLs() -> [URL]
    /// The copy's image as PNG (TIFF converted), if it has one.
    func imagePNG() -> Data?
    /// Whether the copy's first type is an image (a screenshot, Copy Image), not a text with a
    /// rendered picture after it (an editor, a spreadsheet).
    var imageIsFirst: Bool { get }
    /// Replaces the pasteboard's text and returns the change count after the write.
    func setText(_ text: String) -> Int
    /// Replaces the pasteboard with a PNG image (and TIFF for older apps); the change count after.
    func setPNG(_ png: Data) -> Int
    /// Replaces the pasteboard with these file URLs; the change count after.
    func setFiles(_ urls: [URL]) -> Int
}

public nonisolated final class SystemClipboardPasteboard: RemoteClipboardPasteboard, Sendable {
    public static let shared = SystemClipboardPasteboard()
    private let name: NSPasteboard.Name
    private static let imageTypes: Set<NSPasteboard.PasteboardType> = [.png, .tiff]

    public init(name: NSPasteboard.Name = .general) {
        self.name = name
    }

    private func board() -> NSPasteboard { NSPasteboard(name: name) }

    public var changeCount: Int { board().changeCount }
    public func text() -> String? { board().string(forType: .string) }
    public func fileURLs() -> [URL] {
        let urls = board().readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        return urls ?? []
    }
    public func imagePNG() -> Data? {
        let pasteboard = board()
        if let png = pasteboard.data(forType: .png) { return png }
        guard let tiff = pasteboard.data(forType: .tiff),
              let source = CGImageSourceCreateWithData(tiff as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        return image.pngData()
    }
    public var imageIsFirst: Bool {
        guard let first = board().types?.first else { return false }
        return Self.imageTypes.contains(first)
    }
    public func setText(_ text: String) -> Int {
        let pasteboard = board()
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        return pasteboard.changeCount
    }
    public func setPNG(_ png: Data) -> Int {
        let pasteboard = board()
        pasteboard.clearContents()
        pasteboard.setData(png, forType: .png)
        if let tiff = NSBitmapImageRep(data: png)?.tiffRepresentation { pasteboard.setData(tiff, forType: .tiff) }
        return pasteboard.changeCount
    }
    public func setFiles(_ urls: [URL]) -> Int {
        let pasteboard = board()
        pasteboard.clearContents()
        pasteboard.writeObjects(urls as [NSURL])
        return pasteboard.changeCount
    }
}

/// Whether a session may sync its clipboard: the `remoteDesktop.clipboard` setting, and for
/// `ownDevicesOnly` only a session to one of the person's own devices.
public nonisolated struct RemoteClipboardPolicy {
    public init() {}

    public static func allows(_ setting: RemoteDesktopSettings.Clipboard, ownDevice: Bool) -> Bool {
        switch setting {
        case .always: true
        case .ownDevicesOnly: ownDevice
        case .never: false
        }
    }
}

/// Moves clipboard text, images and files between one session and this Mac's pasteboard. The deciding (what is new,
/// what the host already has, paced parts, size bound) is the Rust core's, behind the channel; this
/// only notices a pasteboard change and writes the host's text. Every pasteboard read and write runs off
/// the main thread on ``BackgroundWork``'s `.system` lane so a slow `pboard` daemon or lazy provider can
/// never stall the main thread (cmux#77182). The pasteboard is checked when the pane becomes key
/// (`checkNow()`, called by the owner) and on a slow timer. Nothing is offered while the session does
/// not hold control.
@MainActor
public final class RemoteClipboardBridge {
    /// How often an active session reads the pasteboard's change count.
    public static let interval: Duration = .milliseconds(750)

    private nonisolated enum CheckOutcome: Sendable {
        case baseline(Int)
        case unchanged
        case skipped(Int)
        case offer(Int, RemoteClipboardItem?)
        case files(Int, [URL], RemoteClipboardItem?)
    }

    private let channel: any RemoteClipboardChannel
    private let pasteboard: any RemoteClipboardPasteboard
    private let holdsControl: @MainActor () -> Bool
    private let stage: RemoteClipboardFileStage
    /// The blocking-work lanes pasteboard IPC (`.system`) and file reads/writes (`.files`) run on.
    private let work = BackgroundWork()
    private nonisolated static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "remote-clipboard")
    private let timer = DemandTimer(owner: "RemoteClipboardBridge.check")
    private var seenChangeCount: Int?
    private var receiveTask: Task<Void, Never>?
    /// Serial chain of off-main pasteboard reads and host writes, so `seenChangeCount` never races.
    private var pasteboardOp: Task<Void, Never>?
    private var checkInFlight = false
    private var checkQueued = false
    /// A copy's file read in flight.
    private var pendingRead: Task<Void, Never>?
    private var running = false

    /// `holdsControl`: whether the session is in control now (view only sends nothing).
    public init(channel: any RemoteClipboardChannel, pasteboard: any RemoteClipboardPasteboard = SystemClipboardPasteboard.shared,
                stage: RemoteClipboardFileStage = RemoteClipboardFileStage(),
                holdsControl: @escaping @MainActor () -> Bool) {
        self.channel = channel
        self.pasteboard = pasteboard
        self.stage = stage
        self.holdsControl = holdsControl
    }

    nonisolated deinit {
        timer.cancel()
        receiveTask?.cancel()
        pasteboardOp?.cancel()
        pendingRead?.cancel()
    }

    public func start() {
        guard !running else { return }
        running = true
        let items = channel.clipboardItems()
        // task-owner: this session's host items; ends with the session or `stop()`
        receiveTask = Task { [weak self] in
            for await item in items { self?.apply(hostItem: item) }
            // The stream finishes with the session: stop reading the pasteboard.
            if !Task.isCancelled { self?.stop() }
        }
        // Capture the initial pasteboard baseline off the main thread so what was already copied
        // when the session started is never sent as a new copy.
        checkNow()
        arm()
    }

    public func stop() {
        running = false
        checkInFlight = false
        checkQueued = false
        timer.cancel()
        receiveTask?.cancel()
        receiveTask = nil
        pasteboardOp?.cancel()
        pasteboardOp = nil
        pendingRead?.cancel()
        pendingRead = nil
    }

    /// Offers the pasteboard's copy when it changed since the last look and the session holds
    /// control: files first (a Finder copy also carries the names as text and an icon), then an
    /// image when it is the copy's first type or there is no text, then the text. Runs off the
    /// main thread and coalesces overlapping checks.
    public func checkNow() {
        guard running else { return }
        if checkInFlight {
            checkQueued = true
            return
        }
        checkInFlight = true
        let previous = pasteboardOp
        let pasteboard = pasteboard, work = work
        let maxBytes = RemoteRdClipboard.maxMediaBytes
        // task-owner: pasteboardOp; one coalesced off-main pasteboard check, cancelled by `stop()`
        pasteboardOp = Task { [weak self] in
            await previous?.value
            guard !Task.isCancelled, let self, self.running else {
                self?.finishCheck()
                return
            }
            let seen = self.seenChangeCount
            let holds = self.holdsControl()
            let carriesMedia = self.channel.clipboardCarriesMedia
            let outcome = try? await work.run(.userVisible, mayBlock: .system) {
                Self.readPasteboard(pasteboard, seenChangeCount: seen, holdsControl: holds,
                                    carriesMedia: carriesMedia, maxBytes: maxBytes)
            }
            guard !Task.isCancelled, self.running else {
                self.finishCheck()
                return
            }
            if let outcome { self.handleCheck(outcome) }
            self.finishCheck()
        }
    }

    /// Waits for any in-flight off-main pasteboard checks, host writes, and file reads (tests).
    func flushForTesting() async {
        while let op = pasteboardOp {
            await op.value
            if let read = pendingRead { await read.value }
            if pasteboardOp == op && !checkInFlight { break }
        }
        while let read = pendingRead {
            await read.value
            if pendingRead == read { break }
        }
    }

    private func finishCheck() {
        checkInFlight = false
        guard checkQueued, running else {
            checkQueued = false
            return
        }
        checkQueued = false
        checkNow()
    }

    private func handleCheck(_ outcome: CheckOutcome) {
        switch outcome {
        case .unchanged:
            return
        case let .baseline(count), let .skipped(count):
            seenChangeCount = count
        case let .offer(count, item):
            seenChangeCount = count
            if let item { channel.offerClipboard(item) }
        case let .files(count, urls, fallback):
            seenChangeCount = count
            let channel = channel, work = work
            let max = RemoteRdClipboard.maxMediaBytes
            pendingRead?.cancel()
            // task-owner: one copy's file read; cancelled by the next copy or `stop()`
            pendingRead = Task { [weak self] in
                guard let read = try? await work.run(.userVisible, mayBlock: .files, { RemoteClipboardFileReader.read(urls, maxBytes: max) }),
                      !Task.isCancelled, let self, self.running, self.seenChangeCount == count else { return }
                switch read {
                case let .files(files): channel.offerClipboard(.files(files))
                case let .tooLarge(bytes): Self.logger.info("clipboard files of \(bytes) bytes not sent (over \(max))")
                case .none: if let fallback { channel.offerClipboard(fallback) }
                }
            }
        }
    }

    /// Reads the pasteboard off the main thread on `.system` lane.
    private nonisolated static func readPasteboard(_ pasteboard: any RemoteClipboardPasteboard, seenChangeCount: Int?,
                                                   holdsControl: Bool, carriesMedia: Bool, maxBytes: Int) -> CheckOutcome {
        let count = pasteboard.changeCount
        guard let seenChangeCount else { return .baseline(count) }
        guard count != seenChangeCount else { return .unchanged }
        // Seen even while view only: a copy made then is not sent when control comes later.
        guard holdsControl else { return .skipped(count) }
        let text = pasteboard.text().flatMap { $0.isEmpty ? nil : $0 }
        guard carriesMedia else {
            return .offer(count, text.map(RemoteClipboardItem.text))
        }
        let urls = pasteboard.fileURLs()
        if !urls.isEmpty {
            return .files(count, urls, readImageOrText(pasteboard: pasteboard, text: text, maxBytes: maxBytes))
        }
        return .offer(count, readImageOrText(pasteboard: pasteboard, text: text, maxBytes: maxBytes))
    }

    /// The copy's image when it is the copy (its first type, or there is no text), else its text.
    private nonisolated static func readImageOrText(pasteboard: any RemoteClipboardPasteboard, text: String?,
                                                    maxBytes: Int) -> RemoteClipboardItem? {
        if text == nil || pasteboard.imageIsFirst, let png = pasteboard.imagePNG() {
            guard png.count <= maxBytes else {
                logger.info("clipboard image of \(png.count) bytes not sent (over \(maxBytes))")
                return nil
            }
            return .png(png)
        }
        return text.map(RemoteClipboardItem.text)
    }

    private func apply(hostItem item: RemoteClipboardItem) {
        // The write is the host's item, not a change to send back. Chained onto `pasteboardOp` so
        // it never races with a concurrent check's `seenChangeCount`.
        let previous = pasteboardOp
        let pasteboard = pasteboard, stage = stage, work = work
        pendingRead?.cancel()
        // task-owner: pasteboardOp; one host copy's off-main write, cancelled by `stop()`
        pasteboardOp = Task { [weak self] in
            await previous?.value
            guard !Task.isCancelled, let self, self.running else { return }
            switch item {
            case let .text(text):
                if let count = try? await work.run(.userVisible, mayBlock: .system, { pasteboard.setText(text) }),
                   !Task.isCancelled, self.running {
                    self.seenChangeCount = count
                }
            case let .png(png):
                if let count = try? await work.run(.userVisible, mayBlock: .system, { pasteboard.setPNG(png) }),
                   !Task.isCancelled, self.running {
                    self.seenChangeCount = count
                }
            case let .files(files):
                do {
                    let urls = try await work.run(.userVisible, mayBlock: .files) { try stage.write(files) }
                    guard !Task.isCancelled, self.running else { return }
                    if let count = try? await work.run(.userVisible, mayBlock: .system, { pasteboard.setFiles(urls) }),
                       !Task.isCancelled, self.running {
                        self.seenChangeCount = count
                    }
                } catch {
                    Self.logger.error("clipboard files from the host not written: \(error.localizedDescription)")
                }
            }
        }
    }

    private func arm() {
        timer.schedule(after: Self.interval) { @MainActor [weak self] in
            guard let self, running else { return }
            checkNow()
            arm()
        }
    }
}
