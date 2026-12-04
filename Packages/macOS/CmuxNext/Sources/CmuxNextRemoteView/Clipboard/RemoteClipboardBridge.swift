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

/// The pasteboard the bridge reads and writes (`NSPasteboard.general`; a fake in tests).
@MainActor
public protocol RemoteClipboardPasteboard: AnyObject {
    var changeCount: Int { get }
    func text() -> String?
    /// The file URLs a copy of files names (Finder), in order; empty for any other copy.
    func fileURLs() -> [URL]
    /// The copy's image as PNG (TIFF converted), if it has one.
    func imagePNG() -> Data?
    /// Raw PNG bytes already on the pasteboard, without converting from TIFF.
    func rawPNG() -> Data?
    /// Raw TIFF bytes on the pasteboard (converted to PNG off the main thread).
    func rawTIFF() -> Data?
    /// Whether this pasteboard writes a companion TIFF alongside PNG (converted off the main thread).
    var writesTIFF: Bool { get }
    /// Whether the copy's first type is an image (a screenshot, Copy Image), not a text with a
    /// rendered picture after it (an editor, a spreadsheet).
    var imageIsFirst: Bool { get }
    /// Replaces the pasteboard's text and returns the change count after the write.
    func setText(_ text: String) -> Int
    /// Replaces the pasteboard with a PNG image (and TIFF for older apps); the change count after.
    func setPNG(_ png: Data) -> Int
    /// Replaces the pasteboard with a PNG image and optional pre-converted TIFF; the change count after.
    func setPNG(_ png: Data, tiff: Data?) -> Int
    /// Replaces the pasteboard with these file URLs; the change count after.
    func setFiles(_ urls: [URL]) -> Int
}

public extension RemoteClipboardPasteboard {
    func rawPNG() -> Data? { imagePNG() }
    func rawTIFF() -> Data? { nil }
    var writesTIFF: Bool { false }
    func setPNG(_ png: Data, tiff: Data?) -> Int { setPNG(png) }
}

@MainActor
public final class SystemClipboardPasteboard: RemoteClipboardPasteboard {
    public static let shared = SystemClipboardPasteboard()
    private let pasteboard = NSPasteboard.general
    private static let imageTypes: Set<NSPasteboard.PasteboardType> = [.png, .tiff]
    public var changeCount: Int { pasteboard.changeCount }
    public func text() -> String? { pasteboard.string(forType: .string) }
    public func fileURLs() -> [URL] {
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        return urls ?? []
    }
    public func rawPNG() -> Data? { pasteboard.data(forType: .png) }
    public func rawTIFF() -> Data? { pasteboard.data(forType: .tiff) }
    public var writesTIFF: Bool { true }
    public func imagePNG() -> Data? {
        if let png = rawPNG() { return png }
        return rawTIFF().flatMap(Self.pngFromTIFF)
    }
    public var imageIsFirst: Bool {
        guard let first = pasteboard.types?.first else { return false }
        return Self.imageTypes.contains(first)
    }
    public func setText(_ text: String) -> Int {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        return pasteboard.changeCount
    }
    public func setPNG(_ png: Data) -> Int {
        setPNG(png, tiff: Self.tiffFromPNG(png))
    }
    public func setPNG(_ png: Data, tiff: Data?) -> Int {
        pasteboard.clearContents()
        pasteboard.setData(png, forType: .png)
        if let tiff { pasteboard.setData(tiff, forType: .tiff) }
        return pasteboard.changeCount
    }
    public func setFiles(_ urls: [URL]) -> Int {
        pasteboard.clearContents()
        pasteboard.writeObjects(urls as [NSURL])
        return pasteboard.changeCount
    }

    /// Converts TIFF bytes to PNG via ImageIO + `CGImage.pngData()` (call off the main thread).
    nonisolated static func pngFromTIFF(_ tiff: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(tiff as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        return cgImage.pngData()
    }

    /// Converts PNG bytes to companion TIFF bytes for older apps (call off the main thread).
    nonisolated static func tiffFromPNG(_ png: Data) -> Data? {
        NSBitmapImageRep(data: png)?.tiffRepresentation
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
/// only notices a pasteboard change and writes the host's text. The pasteboard is read when the
/// pane becomes key (`checkNow()`, called by the owner) and on a slow timer: a change
/// count read, never a busy poll. Nothing is offered while the session does not hold control.
@MainActor
public final class RemoteClipboardBridge {
    /// How often an active session reads the pasteboard's change count.
    public static let interval: Duration = .milliseconds(750)

    private let channel: any RemoteClipboardChannel
    private let pasteboard: any RemoteClipboardPasteboard
    private let holdsControl: @MainActor () -> Bool
    private let stage: RemoteClipboardFileStage
    /// The blocking-work lanes the file reads and writes run on (`.files`).
    private let work = BackgroundWork()
    private static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "remote-clipboard")
    private let timer = DemandTimer(owner: "RemoteClipboardBridge.check")
    private var seenChangeCount: Int
    private var receiveTask: Task<Void, Never>?
    /// A copy's file read or a host copy's file write in flight.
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
        // What is on the pasteboard when the session starts is not a change.
        seenChangeCount = pasteboard.changeCount
    }

    nonisolated deinit {
        timer.cancel()
        receiveTask?.cancel()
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
        arm()
    }

    public func stop() {
        running = false
        timer.cancel()
        receiveTask?.cancel()
        receiveTask = nil
        pendingRead?.cancel()
        pendingRead = nil
    }

    /// Offers the pasteboard's copy when it changed since the last look and the session holds
    /// control: files first (a Finder copy also carries the names as text and an icon), then an
    /// image when it is the copy's first type or there is no text, then the text.
    public func checkNow() {
        guard running else { return }
        let count = pasteboard.changeCount
        guard count != seenChangeCount else { return }
        // Seen even while view only: a copy made then is not sent when control comes later.
        seenChangeCount = count
        pendingRead?.cancel()
        pendingRead = nil
        guard holdsControl() else { return }
        let text = pasteboard.text().flatMap { $0.isEmpty ? nil : $0 }
        guard channel.clipboardCarriesMedia else {
            if let text { channel.offerClipboard(.text(text)) }
            return
        }
        let urls = pasteboard.fileURLs()
        let max = RemoteRdClipboard.maxMediaBytes
        guard urls.isEmpty else {
            // File reads and any TIFF→PNG fallback conversion run off the main thread; a newer copy wins.
            let channel = channel, pendingImage = captureImage(text: text), work = work
            // task-owner: one copy's file read; cancelled by the next copy or `stop()`
            pendingRead = Task { [weak self] in
                guard let outcome = try? await work.run(.userVisible, mayBlock: .files, { () -> (RemoteClipboardFileReader.Read, RemoteClipboardItem?, Int?) in
                    let read = RemoteClipboardFileReader.read(urls, maxBytes: max)
                    guard case .none = read else { return (read, nil, nil) }
                    let fallback = Self.resolveImageOrText(pendingImage, text: text, maxBytes: max)
                    return (read, fallback.item, fallback.oversized)
                }), !Task.isCancelled, let self, self.running, self.seenChangeCount == count else { return }
                switch outcome.0 {
                case let .files(files): channel.offerClipboard(.files(files))
                case let .tooLarge(bytes): Self.logger.info("clipboard files of \(bytes) bytes not sent (over \(max))")
                case .none:
                    if let bytes = outcome.2 {
                        Self.logger.info("clipboard image of \(bytes) bytes not sent (over \(max))")
                    } else if let fallback = outcome.1 {
                        channel.offerClipboard(fallback)
                    }
                }
            }
            return
        }
        switch captureImage(text: text) {
        case let .png(png):
            guard png.count <= max else {
                Self.logger.info("clipboard image of \(png.count) bytes not sent (over \(max))")
                return
            }
            channel.offerClipboard(.png(png))
        case let .tiff(tiff):
            let channel = channel, work = work
            // task-owner: one copy's TIFF→PNG conversion (off main); cancelled by the next copy or `stop()`
            pendingRead = Task { [weak self] in
                guard let resolved = try? await work.run(.userVisible, mayBlock: .cpu, {
                    Self.resolveImageOrText(.tiff(tiff), text: text, maxBytes: max)
                }), !Task.isCancelled, let self, self.running, self.seenChangeCount == count else { return }
                if let bytes = resolved.oversized {
                    Self.logger.info("clipboard image of \(bytes) bytes not sent (over \(max))")
                } else if let item = resolved.item {
                    channel.offerClipboard(item)
                }
            }
        case nil:
            if let text { channel.offerClipboard(.text(text)) }
        }
    }

    private nonisolated enum PendingImage: Sendable {
        case png(Data)
        case tiff(Data)
    }

    /// Captures raw pasteboard image bytes on the main actor without decoding or converting them.
    private func captureImage(text: String?) -> PendingImage? {
        guard text == nil || pasteboard.imageIsFirst else { return nil }
        if let png = pasteboard.rawPNG() { return .png(png) }
        if let tiff = pasteboard.rawTIFF() { return .tiff(tiff) }
        return nil
    }

    /// Converts any TIFF bytes to PNG off the main thread and checks the media size bound.
    nonisolated private static func resolveImageOrText(_ image: PendingImage?, text: String?,
                                                       maxBytes: Int) -> (item: RemoteClipboardItem?, oversized: Int?) {
        let png: Data? = switch image {
        case let .png(data): data
        case let .tiff(data): SystemClipboardPasteboard.pngFromTIFF(data)
        case nil: nil
        }
        if let png {
            guard png.count <= maxBytes else { return (nil, png.count) }
            return (.png(png), nil)
        }
        return (text.map(RemoteClipboardItem.text), nil)
    }

    private func apply(hostItem item: RemoteClipboardItem) {
        pendingRead?.cancel()
        pendingRead = nil
        // The write is the host's item, not a change to send back.
        switch item {
        case let .text(text):
            seenChangeCount = pasteboard.setText(text)
        case let .png(png):
            guard pasteboard.writesTIFF else {
                seenChangeCount = pasteboard.setPNG(png)
                return
            }
            let work = work, expectedCount = seenChangeCount
            // task-owner: one host image's PNG→TIFF conversion (off main); cancelled by the next copy or `stop()`
            pendingRead = Task { [weak self] in
                let tiff = try? await work.run(.userVisible, mayBlock: .cpu) { SystemClipboardPasteboard.tiffFromPNG(png) }
                guard !Task.isCancelled, let self, self.running, self.seenChangeCount == expectedCount else { return }
                self.pendingRead = nil
                self.seenChangeCount = self.pasteboard.setPNG(png, tiff: tiff)
            }
        case let .files(files):
            let stage = stage, work = work, expectedCount = seenChangeCount
            // task-owner: one host copy's file write (off main); cancelled by the next copy or `stop()`
            pendingRead = Task { [weak self] in
                do {
                    let urls = try await work.run(.userVisible, mayBlock: .files) { try stage.write(files) }
                    guard !Task.isCancelled, let self, self.running, self.seenChangeCount == expectedCount else { return }
                    self.pendingRead = nil
                    self.seenChangeCount = self.pasteboard.setFiles(urls)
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
