public import Foundation
import AppKit
import CmuxNextDesign

/// The pasteboard handed to the Rust transfer client. File contents are read
/// there; only a pasteboard image is materialized by the native pasteboard.
public nonisolated struct TerminalFilePaste: Sendable, Encodable {
    public struct Image: Sendable, Encodable {
        public var mime: String
        public var data: Data
    }

    /// The upload an organization's policy refused.
    public struct TurnedOff: Error {
        public init() {}
    }

    public var files: [String]?
    public var image: Image?
}

extension TerminalOutgoing {
    /// The paste a file-paste item hands over. A TIFF is encoded to PNG here, on the session's detached writer task,
    /// so the encode runs off the main thread in its place in the input stream; one that fails throws.
    func filePaste() throws -> TerminalFilePaste {
        switch self {
        case .filePaste(let paste): return paste
        case .filePasteEncoding(let contents):
            guard let image = TerminalPasteboard.imageData(from: contents) else { throw CocoaError(.fileWriteUnknown) }
            return TerminalFilePaste(image: .init(mime: image.fileExtension == "jpg" ? "image/jpeg" : "image/png", data: image.data))
        default: throw CocoaError(.featureUnsupported)
        }
    }
}

/// Serial off-main queue for file/image paste encoding and remote uploads so they never
/// head-of-line block typing, resizes, or focus events on ``TerminalSession``'s writer task.
nonisolated struct TerminalFilePasteQueue: Sendable {
    private let continuation: AsyncStream<TerminalOutgoing>.Continuation
    private let task: Task<Void, Never>

    init(io: any TerminalIO, onFailure: @escaping @MainActor @Sendable (any Error) -> Void) {
        // concurrency-allow: carries only user file/image pastes, produced at human rate
        let (stream, continuation) = AsyncStream<TerminalOutgoing>.makeStream(bufferingPolicy: .unbounded)
        self.continuation = continuation
        task = Task.detached(priority: .userInitiated) {
            for await item in stream {
                do { try await io.pasteFiles(item.filePaste()) }
                catch {
                    if Task.isCancelled { return }
                    await onFailure(error)
                }
            }
        }
    }

    func enqueue(_ item: TerminalOutgoing) {
        continuation.yield(item)
    }

    func cancel() {
        task.cancel()
        continuation.finish()
    }
}

extension TerminalSession {
    /// True means the transfer owns this paste, including any eventual failure.
    /// It must never fall through to inserting a path from this Mac.
    func handOffFilePaste(_ pasteboard: NSPasteboard) -> Bool {
        guard io.uploadsPasteboardFiles else { return false }
        return handOffFilePaste(TerminalPasteboardContents(pasteboard: pasteboard))
    }

    func handOffFilePaste(_ contents: TerminalPasteboardContents) -> Bool {
        guard io.uploadsPasteboardFiles else { return false }
        let payload: TerminalFilePaste
        if !contents.fileURLs.isEmpty {
            payload = TerminalFilePaste(files: contents.fileURLs.map(\.path))
        } else if TerminalPasteboard.pasteText(from: contents)?.isEmpty ?? true,
                  let image = TerminalPasteboard.copiedImageData(from: contents) {
            payload = TerminalFilePaste(image: .init(mime: image.fileExtension == "jpg" ? "image/jpeg" : "image/png", data: image.data))
        } else if TerminalPasteboard.pasteText(from: contents)?.isEmpty ?? true, TerminalPasteboard.hasImageData(contents) {
            // A TIFF (a screenshot) becomes a PNG on the writer task, in its place in the input stream: that encode
            // waited seconds on page-ins on the main thread (hang-watch 3cbda935f7). One that fails reports as an
            // upload that failed (``filePasteFailed(_:)``).
            input.pasteImageEncoding(contents)
            return true
        } else {
            return false
        }
        enqueueFilePaste(payload)
        return true
    }

    func filePasteFailed(_ error: any Error) {
        guard !isClosed, surfaceView.window != nil else { return }
        let why = error is TerminalFilePaste.TurnedOff
            ? String(localized: "terminal.filePaste.failed.managedOff", defaultValue: "Your organization doesn’t allow copying files to other machines.", table: "TerminalFilePaste", bundle: .localizedModule)
            : String(localized: "terminal.filePaste.failed.message", defaultValue: "The upload could not be confirmed. Check the terminal before pasting again.", table: "TerminalFilePaste", bundle: .localizedModule)
        let spec = CmuxDialogSpec(usesTransientMaterial: true,
            title: String(localized: "terminal.filePaste.failed.title", defaultValue: "Couldn’t paste the file", table: "TerminalFilePaste", bundle: .localizedModule),
            lines: [why],
            buttons: [.init(id: "ok", title: String(localized: "terminal.filePaste.failed.dismiss", defaultValue: "Close", table: "TerminalFilePaste", bundle: .localizedModule), role: .cancel)])
        CmuxDialogCenter.shared.present(spec, in: .tab(surfaceView)) { _ in }
    }
}
