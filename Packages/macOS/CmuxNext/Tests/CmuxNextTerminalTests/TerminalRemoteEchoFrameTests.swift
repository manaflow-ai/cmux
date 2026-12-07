import AppKit
import CmuxNextCompat
@testable import CmuxNextDesign
import CmuxNextTestSupport
@testable import CmuxNextTerminal
import Foundation
import GhosttyNextKit
import Testing

/// cmux#64680: a terminal whose shell runs on another machine (Connect to Machine) was drawn one input event behind.
/// The remote's echo was parsed in a few milliseconds, but the screen showed it only with the next key or click.
///
/// Through the real session and Ghostty surface in a window: a key goes in through the surface (Ghostty encodes it and
/// writes `io_write_cb`), the IO hands it to a scripted remote that answers a few milliseconds later, as a remote
/// shell's echo over a LAN link does, and nothing else is typed. The frame the surface's layer shows (its IOSurface)
/// must then hold the echo: the marker the remote wrote after the echoed key has glyph pixels in its cell. A frame that
/// is presented after the parse but drawn from the state before it does not pass (the typing probe's `contents` mark
/// counted such a frame as the echo's).
@MainActor @Suite(.serialized, .closesItsWindows, .timeLimit(.minutes(2)),
                  .enabled(if: ["CMUX_TEST_REQUIRE_GUI", "CMUX_CI_DISPLAY_ROUTED"].contains { ProcessInfo.processInfo.environment[$0] == "1" }))
struct TerminalRemoteEchoFrameTests {
    /// The session's writer hands each write to the remote.
    nonisolated final class LinkIO: TerminalIO {
        let events: AsyncStream<TerminalIOEvent>
        private let continuation: AsyncStream<TerminalIOEvent>.Continuation
        let onWrite = Mutex<(@MainActor @Sendable (Data) -> Void)?>(nil)
        let predictsEcho: Bool

        init(predictsEcho: Bool) {
            self.predictsEcho = predictsEcho
            // concurrency-allow: test IO; finite script
            (events, continuation) = AsyncStream<TerminalIOEvent>.makeStream(bufferingPolicy: .unbounded)
        }

        func write(_ data: Data) async {
            guard let deliver = onWrite.withLock({ $0 }) else { return }
            await MainActor.run { deliver(data) }
        }

        func resize(cols: Int, rows: Int, pixelWidth: Int, pixelHeight: Int) async {}

        /// Output from the remote, through the session's event loop (the path a daemon's output takes).
        func send(_ bytes: Data) { continuation.yield(.output(bytes)) }
        func finish() { continuation.finish() }
    }

    struct Case: CustomStringConvertible, Sendable {
        /// The IO says its shell runs on another machine (``TerminalIO/predictsEcho``): a remote terminal.
        var remote: Bool
        /// Predictive local echo turned on (only for a remote terminal).
        var predict: Bool
        /// The output comes as the answer to a typed key; false: output alone, with no key before it.
        var afterKey: Bool
        /// Milliseconds between the key reaching the remote and its answer reaching the surface's lane.
        var answerMs: Int
        /// Subviews over the surface: `.asIs` keeps what the session made (a remote terminal's prediction overlay),
        /// `.none` takes every subview off the surface view, `.plainLayer` adds a hidden layer-backed view to it.
        var subviews: Subviews = .asIs
        enum Subviews: String, Sendable { case asIs, none, plainLayer }
        var description: String {
            "remote=\(remote) predict=\(predict) afterKey=\(afterKey) answerMs=\(answerMs) subviews=\(subviews.rawValue)"
        }
    }

    nonisolated static let cases: [Case] = [
        Case(remote: true, predict: false, afterKey: true, answerMs: 8),
        Case(remote: true, predict: true, afterKey: true, answerMs: 8),
        Case(remote: true, predict: false, afterKey: true, answerMs: 40),
        Case(remote: true, predict: false, afterKey: false, answerMs: 8),
        Case(remote: false, predict: false, afterKey: true, answerMs: 8),
        Case(remote: false, predict: false, afterKey: false, answerMs: 8),
        Case(remote: true, predict: false, afterKey: true, answerMs: 8, subviews: .none),
        Case(remote: true, predict: false, afterKey: false, answerMs: 8, subviews: .none),
        Case(remote: false, predict: false, afterKey: true, answerMs: 8, subviews: .plainLayer),
        Case(remote: false, predict: false, afterKey: false, answerMs: 8, subviews: .plainLayer),
    ]

    /// The marker the remote writes after each echoed key: its cell must show glyph pixels.
    static let marker = "WW"

    @Test(arguments: cases)
    func anEchoAloneReachesTheScreen(_ testCase: Case) async throws {
        _ = NSApplication.shared
        _ = GhosttyRuntime.shared // runs ghostty_init and creates the app the surface needs
        let io = LinkIO(predictsEcho: testCase.remote)
        // A test window is never seen by the window server as visible: without this its surface counts as occluded
        // and draws nothing (HibernatedTerminalPictureTests does the same).
        let drew = WindowDrawPolicy.drawsWhenOccluded
        WindowDrawPolicy.drawsWhenOccluded = true
        let session = TerminalSession(io: io)
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 900, height: 600), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
        session.view.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        window.contentView?.addSubview(session.view)
        window.orderFrontRegardless()
        session.view.layoutSubtreeIfNeeded()
        defer {
            io.onWrite.withLock { $0 = nil }
            io.finish()
            session.close()
            window.closeAfterTest()
            WindowDrawPolicy.drawsWhenOccluded = drew
        }
        try #require(session.surfaceView.surface != nil, "libghostty created no surface")
        if testCase.remote {
            let engine = try #require(session.echo?.engine, "a remote IO's session has no prediction engine")
            engine.set(enabled: testCase.predict, remote: true)
        }
        switch testCase.subviews {
        case .asIs: break
        case .none: session.surfaceView.subviews.forEach { $0.removeFromSuperview() }
        case .plainLayer:
            let plain = NSView(frame: NSRect(x: 0, y: 0, width: 20, height: 20))
            plain.wantsLayer = true
            plain.isHidden = true
            session.surfaceView.addSubview(plain)
        }
        print("ECHO-FRAME subviews of \(testCase): \(session.surfaceView.subviews.map { String(describing: type(of: $0)) })")
        session.focus()
        let answer = Duration.milliseconds(testCase.answerMs)
        io.onWrite.withLock {
            $0 = { bytes in
                Task { @MainActor in
                    try? await Task.sleep(for: answer) // test: the link's round trip
                    io.send(bytes + Data(Self.marker.utf8))
                }
            }
        }
        io.send(Data("$ ".utf8))
        try await Self.settle(session) // the prompt's frame lands and the surface rests

        let presentsBefore = session.surfaceView.bridge.takeUnretainedValue().presents.count
        if testCase.afterKey {
            session.sendText("a")
        } else {
            io.send(Data(("a" + Self.marker).utf8))
        }
        // Nothing else happens: no key, no click, no resize. Ghostty's cursor blink is the only other redraw.
        try await Task.sleep(for: .milliseconds(600)) // test: far past the answer and a few display refreshes
        let text = session.surfaceView.viewportText() ?? ""
        let parsed = text.contains("$ a" + Self.marker)
        let presentsAfter = session.surfaceView.bridge.takeUnretainedValue().presents.count
        let read: Bool? = Self.markerShown(session)
        let shown = try #require(read, "no frame to read")
        let presenter = TerminalFramePresenter.forWindow(window)
        let state = session.surfaceView.hostFrame(present: false)
        let line = "\(testCase): parsed=\(parsed) markerShown=\(shown) presents \(presentsBefore)->\(presentsAfter) "
            + "hostFrame=\(state.rawValue) presenter=\(presenter.debugState(of: session.surfaceView))"
        print("ECHO-FRAME \(line)")
        try #require(parsed, "the echo never reached the terminal: \(line) text=\(text.prefix(40))")
        #expect(shown, "the echo was parsed but the frame on screen does not show it: \(line)")
    }

    /// Waits until the prompt is parsed and drawn, then a little longer so the surface rests (no frame in flight).
    static func settle(_ session: TerminalSession) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if session.surfaceView.presentedFrame != nil, session.surfaceView.viewportText()?.hasPrefix("$ ") == true { break }
            try await Task.sleep(for: .milliseconds(10)) // test: the first frame lands
        }
        try #require(session.surfaceView.presentedFrame != nil, "the surface presented no frame")
        try await Task.sleep(for: .milliseconds(300)) // test: the prompt's frames finish
    }

    /// Whether the presented frame shows glyph pixels in the marker's first cell (row 0, column 3: "$ a" then the
    /// marker). The terminal's background is read from the frame's bottom-right pixel, below every line of text.
    static func markerShown(_ session: TerminalSession) -> Bool? {
        let view = session.surfaceView
        guard let surface = view.surface, let image = view.snapshot(maxPixelSize: 100_000) else { return nil }
        var metrics = ghostty_surface_grid_metrics_s()
        guard ghostty_surface_grid_metrics(surface, &metrics), metrics.cell_width > 0, metrics.cell_height > 0,
              view.bounds.width > 0 else { return nil }
        let scale = CGFloat(image.width) / view.bounds.width
        let column = 3.0
        let x0 = Int(((metrics.padding_left + column * metrics.cell_width) * scale).rounded(.up)) + 1
        let x1 = Int(((metrics.padding_left + (column + 1) * metrics.cell_width) * scale).rounded(.down)) - 1
        let y0 = Int((metrics.padding_top * scale).rounded(.up)) + 1
        let y1 = Int(((metrics.padding_top + metrics.cell_height) * scale).rounded(.down)) - 1
        guard x1 > x0, y1 > y0, let pixels = Self.rgba(image) else { return nil }
        let width = image.width
        func pixel(_ x: Int, _ y: Int) -> (Int, Int, Int) {
            let offset = (y * width + x) * 4
            return (Int(pixels[offset]), Int(pixels[offset + 1]), Int(pixels[offset + 2]))
        }
        let background = pixel(image.width - 2, image.height - 2)
        var ink = 0
        for y in y0..<y1 {
            for x in x0..<x1 {
                let (r, g, b) = pixel(x, y)
                if abs(r - background.0) + abs(g - background.1) + abs(b - background.2) > 96 { ink += 1 }
            }
        }
        // A "W" fills a good part of its cell; anti-aliasing noise is a few pixels.
        return ink >= max(8, (x1 - x0) * (y1 - y0) / 20)
    }

    /// The image's pixels as 8-bit RGBA, top row first.
    static func rgba(_ image: CGImage) -> [UInt8]? {
        var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: image.width, height: image.height,
                                          bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return true
        }
        return drawn ? pixels : nil
    }
}
