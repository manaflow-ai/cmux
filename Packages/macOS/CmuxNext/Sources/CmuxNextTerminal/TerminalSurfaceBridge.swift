import Foundation
import CmuxNextWakeups
import GhosttyNextKit

/// Per-surface userdata handed to Ghostty as both `userdata` and
/// `io_write_userdata` (ghostty.h:607, :629).
///
/// Retained for the surface's lifetime and released only after
/// `ghostty_surface_free` returns, because free joins the IO thread that may
/// still be inside `io_write_cb`.
nonisolated final class SurfaceBridge: @unchecked Sendable {
    let input: TerminalInputSink
    /// The terminal's predictive echo engine (nil: it does not predict): it sees each write before it goes out.
    let prediction: TerminalEchoPrediction?
    /// Main-actor only. Weak so a late callback after the view deinitializes
    /// is a no-op.
    @MainActor weak var view: TerminalSurfaceView?
    /// The font scale after each font size change (nil: the configured
    /// size), `TerminalFontScale.observe`.
    @MainActor var onFontScaleChange: ((Double?) -> Void)?
    /// The last font scale Ghostty reported, nil at the configured size.
    @MainActor var fontScale: Double?
    /// True once Ghostty reported any font size change (a zoom, a reset or a set).
    @MainActor var fontScaleChanged = false

    /// The cached answers to Ghostty's link filter (cx-do47.1).
    let linkFilter = TerminalLinkFilter()
    /// Each frame Ghostty shows on the surface's layer (Ghostty's present callback).
    let presents: TerminalPresents

    init(input: TerminalInputSink, prediction: TerminalEchoPrediction? = nil) {
        self.input = input
        self.prediction = prediction
        presents = TerminalPresents(prediction: prediction)
        // An answer that changed shows at once: the pointer goes to Ghostty again.
        linkFilter.onChange { [weak self] in
            MainDelivery().run { self?.sendPointerAgain() }
        }
    }

    static func from(_ raw: UnsafeMutableRawPointer?) -> SurfaceBridge? {
        guard let raw else { return nil }
        return Unmanaged<SurfaceBridge>.fromOpaque(raw).takeUnretainedValue()
    }
}

/// Everything a session sends to its ``TerminalIO``, in one ordered stream
/// so a resize never overtakes input typed before it.
nonisolated enum TerminalOutgoing: Sendable {
    case bytes(Data)
    case filePaste(TerminalFilePaste)
    /// A pasted image that needs a PNG encode (a TIFF): encoded on the writer task, then handed over as a file paste.
    case filePasteEncoding(TerminalPasteboardContents)
    /// The writer's own paste ended, in its place among what was typed meanwhile (``TerminalPasteHold``).
    case filePasteEnded(Int, failed: Bool)
    case resize(TerminalGridSize, pixelWidth: Int, pixelHeight: Int)
    case focusGained
    /// Take over from the "Sized for" chip.
    case takeOverSize(setLatest: Bool)
    /// The user clicked a disconnected terminal: re-attach.
    case reconnect
    /// The mirror needs a full snapshot from the owner.
    case resync(TerminalResyncReason)
}

/// Ordered hand-off from Ghostty's IO thread to the async `TerminalIO.write`.
/// One continuation per session, shared by every surface the session swaps
/// in, so input order survives a surface swap.
nonisolated struct TerminalInputSink: Sendable {
    private let continuation: AsyncStream<TerminalOutgoing>.Continuation
    /// Every byte sent, the newest kept: Toggle Terminal and Chat's draft carry reads it.
    let typed: TerminalTypedTail

    init(continuation: AsyncStream<TerminalOutgoing>.Continuation, typed: TerminalTypedTail = TerminalTypedTail()) {
        self.continuation = continuation
        self.typed = typed
    }

    func send(_ data: Data) {
        typed.record(data)
        continuation.yield(.bytes(data))
    }

    func pasteFiles(_ pasteboard: TerminalFilePaste) {
        typed.forget() // the daemon types the paths: the bytes no longer show the input
        continuation.yield(.filePaste(pasteboard))
    }

    func pasteImageEncoding(_ contents: TerminalPasteboardContents) {
        typed.forget()
        continuation.yield(.filePasteEncoding(contents))
    }

    func pasteEnded(_ id: Int, failed: Bool) {
        continuation.yield(.filePasteEnded(id, failed: failed))
    }

    func resize(_ grid: TerminalGridSize, pixelWidth: Int, pixelHeight: Int) {
        continuation.yield(.resize(grid, pixelWidth: pixelWidth, pixelHeight: pixelHeight))
    }

    func reconnect() {
        continuation.yield(.reconnect)
    }

    func resync(_ reason: TerminalResyncReason) {
        continuation.yield(.resync(reason))
    }

    func focusGained() {
        continuation.yield(.focusGained)
    }

    func takeOverSize(setLatest: Bool) {
        continuation.yield(.takeOverSize(setLatest: setLatest))
    }

    func finish() {
        continuation.finish()
    }
}

/// `io_write_cb`: runs on Ghostty's IO thread. Copies the bytes and hands them
/// to the session's ordered writer.
nonisolated func ghosttyIOWrite(_ userdata: UnsafeMutableRawPointer?, _ bytes: UnsafePointer<CChar>, _ length: UInt) {
    guard let bridge = SurfaceBridge.from(userdata), length > 0 else { return }
    TypingLatencyProbe.shared.mark(.ioWrite)
    let data = Data(bytes: bytes, count: Int(length))
    bridge.prediction?.sent(data)
    bridge.input.send(data)
}
