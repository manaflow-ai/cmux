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

/// The session's writer: sends everything the session queued to its ``TerminalIO``, in order. A file or image paste
/// uploads beside it, so resizes, focus and mouse reports never wait for one; what is typed after it does
/// (``TerminalPasteHold``). One paste uploads at a time.
nonisolated enum TerminalOutgoingWriter {
    static func run(_ outgoing: AsyncStream<TerminalOutgoing>, to io: any TerminalIO, input: TerminalInputSink,
                    prediction: TerminalEchoPrediction?, onPastesOver: @escaping @MainActor @Sendable () -> Void,
                    onPasteFailure: @escaping @MainActor @Sendable () -> Void) async {
        var hold = TerminalPasteHold()
        var paste: Task<Void, Never>?
        defer { paste?.cancel() }
        for await item in outgoing {
            let steps: [TerminalPasteHold.Step]
            switch item {
            case .bytes(let data) where !hold.isHolding:
                await io.write(data)
                continue
            case .report(let data):
                await io.write(data)
                continue
            case .bytes, .keysBehindPaste, .filePaste, .filePasteEncoding: steps = hold.take(item)
            case .filePasteEnded(let id, let failed): steps = hold.ended(id, failed: failed)
            case .resize(let grid, let width, let height):
                await io.resize(cols: grid.columns, rows: grid.rows, pixelWidth: width, pixelHeight: height)
                continue
            case .focusGained:
                await io.focusGained()
                continue
            case .takeOverSize(let setLatest):
                await io.takeOverSize(setLatest: setLatest)
                continue
            case .reconnect:
                await io.reconnectRequested()
                continue
            case .resync(let reason):
                await io.resyncRequested(reason: reason)
                continue
            }
            input.pastes.holds(hold.waiting)
            for step in steps {
                switch step {
                case .write(let data, let echoes):
                    if echoes { prediction?.sent(data) }
                    await io.write(data)
                case .cancel: paste?.cancel()
                case .over(let pastes):
                    input.pastes.over(pastes)
                    // Typed bytes never wait for the main thread: it hears of this when it runs, and reads the count then.
                    Task { @MainActor in onPastesOver() }
                case .forgetTyped: input.typed.forget()
                case .start(let item, let id):
                    paste = Task.detached(priority: .userInitiated) {
                        do {
                            try await io.pasteFiles(item.filePaste())
                            input.pasteEnded(id, failed: false)
                        } catch {
                            if Task.isCancelled { return }
                            input.pasteEnded(id, failed: true)
                            await onPasteFailure()
                        }
                    }
                }
            }
        }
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
        defer { pastesChanged() }
        let payload: TerminalFilePaste
        if !contents.fileURLs.isEmpty {
            payload = TerminalFilePaste(files: contents.fileURLs.map(\.path))
        } else if TerminalPasteboard.pasteText(from: contents)?.isEmpty ?? true,
                  let image = TerminalPasteboard.copiedImageData(from: contents) {
            payload = TerminalFilePaste(image: .init(mime: image.fileExtension == "jpg" ? "image/jpeg" : "image/png", data: image.data))
        } else if TerminalPasteboard.pasteText(from: contents)?.isEmpty ?? true, TerminalPasteboard.hasImageData(contents) {
            // A TIFF (a screenshot) becomes a PNG on the writer task, in its place in the input stream: that encode
            // waited seconds on page-ins on the main thread (hang-watch 3cbda935f7). One that fails reports as an
            // upload that failed (``filePasteFailed()``).
            input.pasteImageEncoding(contents)
            return true
        } else {
            return false
        }
        enqueueFilePaste(payload)
        return true
    }

    /// Closes this view for the one that replaces it. Nil without a paste underway. With one, the upload ends here and
    /// its file does not come: what was typed behind it and may still go out, for the new view, which then says so
    /// (``filePasteFailed()``).
    public func closeHandingOffPaste() -> [Data]? {
        defer { close() }
        return input.pastes.any ? input.pastes.textWithoutPaste : nil
    }

    /// Says that a paste did not arrive: now, or as soon as this view is in a window.
    public func filePasteFailed() {
        guard !isClosed else { return }
        owesPasteNotice = surfaceView.window == nil
        guard !owesPasteNotice else { return }
        TerminalPasteNotice.present(in: surfaceView)
    }
}

/// The pane's word that a paste did not arrive.
@MainActor enum TerminalPasteNotice {
    static func present(in view: TerminalSurfaceView) {
        let spec = CmuxDialogSpec(usesTransientMaterial: true,
            title: String(localized: "terminal.filePaste.failed.title", defaultValue: "Couldn’t paste the file", table: "TerminalFilePaste", bundle: .localizedModule),
            lines: [String(localized: "terminal.filePaste.failed.message", defaultValue: "The upload could not be confirmed. Check the terminal before pasting again.", table: "TerminalFilePaste", bundle: .localizedModule)],
            buttons: [.init(id: "ok", title: String(localized: "terminal.filePaste.failed.dismiss", defaultValue: "Close", table: "TerminalFilePaste", bundle: .localizedModule), role: .cancel)])
        CmuxDialogCenter.shared.present(spec, in: .tab(view)) { _ in }
    }
}
