import CmuxNextWakeups
import Foundation

/// C entry for the page capture worker's lines (`cmux_shim_capture_line_fn`).
let cefPageCaptureLineCallback: CEFShimCapture.LineFn = { context, line in
    CEFPageCaptureLines.received(context, line)
}

/// The seam where the page capture worker's lines reach ``CEFPageCapture`` on the main actor
/// (`cmux_shim_capture_prepare`'s callback). Each prepare hands the shim one retain of it as the callback's
/// context; the shim gives it back with its last call (a nil line) once it replaced that worker or shut down.
@MainActor final class CEFPageCaptureLines {
    weak var capture: CEFPageCapture?

    /// The callback and context for one `prepare`. `release` takes the retain back when the shim did not keep it
    /// (the prepare failed).
    func retained() -> (callback: CEFShimCapture.LineFn, context: UnsafeMutableRawPointer, release: () -> Void) {
        let retained = Unmanaged.passRetained(self)
        return (cefPageCaptureLineCallback, retained.toOpaque(), { retained.release() })
    }

    /// C entry: a line (copied here; the shim's buffer lives only for this call), or nil for the shim's last call.
    /// The shim calls on the CEF UI thread, which is the main thread: the line is delivered inline, in order.
    nonisolated static func received(_ context: UnsafeMutableRawPointer?, _ line: UnsafePointer<CChar>?) {
        guard let context else { return }
        let address = UInt(bitPattern: context)
        let text = line.map { String(cString: $0) }
        MainDelivery().run { deliver(address, text) }
    }

    private static func deliver(_ address: UInt, _ line: String?) {
        guard let pointer = UnsafeMutableRawPointer(bitPattern: address) else { return }
        let lines = Unmanaged<CEFPageCaptureLines>.fromOpaque(pointer)
        guard let line else { return lines.release() }
        lines.takeUnretainedValue().capture?.workerSaid(line)
    }
}
