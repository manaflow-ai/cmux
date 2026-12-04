import CmuxNextWakeups
import Foundation

/// C entry for the page capture worker's lines (`cmux_shim_capture_line_fn`).
let cefPageCaptureLineCallback: CEFShimCapture.LineFn = { context, line in
    CEFPageCaptureLines.received(context, line)
}

/// The seam where the page capture worker's lines reach ``CEFPageCapture`` on the main actor
/// (`cmux_shim_capture_prepare`'s callback). Each prepare gets its own sink and hands the shim one retain of it as the
/// callback's context; the shim gives it back with its last call (a nil line) once it replaced that worker or shut
/// down.
@MainActor final class CEFPageCaptureLines {
    weak var capture: CEFPageCapture?
    /// Which of the capture's prepares this sink serves (``CEFPageCapture/workerSaid(_:sink:)``).
    let sink: Int

    init(capture: CEFPageCapture, sink: Int) {
        self.capture = capture
        self.sink = sink
    }

    /// The callback and context for one `prepare`. `release` takes the retain back when the shim did not keep it
    /// (the prepare failed).
    func retained() -> (callback: CEFShimCapture.LineFn, context: UnsafeMutableRawPointer, release: () -> Void) {
        let retained = Unmanaged.passRetained(self)
        return (cefPageCaptureLineCallback, retained.toOpaque(), { retained.release() })
    }

    /// Reads the worker's lines off the main actor (JSON decoding is work a burst of lines would put on it), one at
    /// a time, in the order the shim gave them; each then goes to the main queue, which keeps that order.
    private nonisolated static let reading = DispatchQueue(label: "com.cmuxterm.app.next.page-capture-lines")

    /// C entry: a line (copied here; the shim's buffer lives only for this call), or nil for the shim's last call.
    /// The shim calls on the CEF UI thread (the main thread); the line is read on ``reading``, then delivered on the
    /// main actor after every line before it. A sink a later prepare replaced is dropped there by its number, as the
    /// shim drops its own old generation.
    nonisolated static func received(_ context: UnsafeMutableRawPointer?, _ line: UnsafePointer<CChar>?) {
        guard let context else { return }
        let address = UInt(bitPattern: context)
        let text = line.map { String(cString: $0) }
        reading.async {
            let said = text.flatMap { CEFPageCaptureWorkerLine(json: $0) }
            MainDelivery().run { deliver(address, last: text == nil, said) }
        }
    }

    private static func deliver(_ address: UInt, last: Bool, _ line: CEFPageCaptureWorkerLine?) {
        guard let pointer = UnsafeMutableRawPointer(bitPattern: address) else { return }
        let sink = Unmanaged<CEFPageCaptureLines>.fromOpaque(pointer)
        if last { return sink.release() }
        let lines = sink.takeUnretainedValue()
        guard let line else { return }
        lines.capture?.workerSaid(line, sink: lines.sink)
    }
}
