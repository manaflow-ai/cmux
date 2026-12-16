import AppKit
import CmuxRemoteLayerWire
import Darwin
import Foundation
import os
import Testing
@testable import CmuxRemoteLayerKit

/// The helper's resize path: which sizes it draws and when (``RemoteLayerGeometryArrivals``), and its DEV timings
/// (``RemoteLayerResizeTimings``).
@Suite("Resize path")
struct RemoteLayerResizePathTests {
    @Test("a geometry is the newest only when none was read after it")
    func arrivals() {
        let arrivals = RemoteLayerGeometryArrivals()
        arrivals.arrived(at: 10)
        arrivals.arrived(at: 20)
        arrivals.arrived(at: 30)
        for (read, newer) in [(UInt64(10), true), (20, true), (30, false)] {
            let handled = arrivals.handled()
            #expect(handled.read == read)
            #expect(handled.newer == newer)
        }
        // One not counted (a reset came between): no time, and nothing newer.
        let uncounted = arrivals.handled()
        #expect(uncounted.read == nil)
        #expect(!uncounted.newer)
        arrivals.arrived(at: 40)
        arrivals.reset()
        #expect(arrivals.handled().read == nil)
    }

    @Test("the deadline is cmux's rule: the next vsync cmux's frame makes, less an eighth of a frame")
    func vsyncDeadline() {
        let period = 1.0 / 60
        // 5 ms after a vsync at 10 s: the next one, 16.7 ms after it, less 2.08 ms.
        let deadline = RemoteLayerResizeTimings.vsyncDeadline(now: 10_005_000_000, last: 10, period: period)
        #expect(abs(Double(deadline) / 1e9 - (10 + period - period / 8)) < 1e-6)
        // 15 ms after it: that vsync less its margin is under 1 ms away, so the one after.
        let late = RemoteLayerResizeTimings.vsyncDeadline(now: 10_015_000_000, last: 10, period: period)
        #expect(abs(Double(late) / 1e9 - (10 + 2 * period - period / 8)) < 1e-6)
        // No display period known: 60 Hz, a margin of at least 2 ms.
        let unknown = RemoteLayerResizeTimings.vsyncDeadline(now: 10_005_000_000, last: 10, period: 0)
        #expect(abs(Double(unknown) / 1e9 - (10 + period - 0.002083)) < 1e-5)
    }

    @Test("a sample is one JSON line, its times in microseconds from the read")
    func line() throws {
        var sample = RemoteLayerResizeTimings.Sample()
        sample.width = 640
        sample.height = 480
        sample.read = 1_000_000
        sample.handled = 1_250_000
        sample.committed = 4_000_000
        sample.vsyncDeadline = 9_000_000
        sample.fence = 7
        sample.merged = 2
        let line = RemoteLayerResizeTimings.line(sample)
        #expect(line.hasSuffix("\n"))
        let object = try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        #expect(object["w"] as? Double == 640)
        #expect(object["handled_us"] as? Double == 250)
        #expect(object["committed_us"] as? Double == 3000)
        #expect(object["vsync_deadline_us"] as? Double == 8000)
        #expect(object["fence"] as? Int == 7)
        #expect(object["carried"] is NSNull)
        #expect(object["laid_out_us"] is NSNull)
        #expect(object["merged"] as? Int == 2)
    }

    #if DEBUG
    @Test("the timings and the comparison switches are off unless the environment or the arguments name them")
    func switches() throws {
        #expect(RemoteLayerResizeTimings.fromEnvironment([:], arguments: ["helper"]) == nil)
        #expect(RemoteLayerResizeTimings.fromEnvironment(["CMUX_REMOTE_LAYER_TIMINGS": "/tmp/a.jsonl"], arguments: []) != nil)
        #expect(RemoteLayerResizeTimings.fromEnvironment([:], arguments: ["helper", "--remote-layer-timings", "/tmp/b.jsonl"]) != nil)
        #expect(RemoteLayerResizeTuning.fromEnvironment([:], arguments: []) == RemoteLayerResizeTuning())
        #expect(RemoteLayerResizeTuning.fromEnvironment(["CMUX_REMOTE_LAYER_TUNING": "x, two-hops"], arguments: []).twoHops)
        #expect(RemoteLayerResizeTuning.fromEnvironment([:], arguments: ["--remote-layer-tuning", "two-hops"]).twoHops)
        let all = RemoteLayerResizeTuning.fromEnvironment(["CMUX_REMOTE_LAYER_TUNING": "no-activity,default-qos"], arguments: [])
        #expect(all == RemoteLayerResizeTuning(twoHops: false, noActivity: true, defaultQoS: true))
        #expect(RemoteLayerResizeTuning.fromEnvironment([:], arguments: ["--remote-layer-tuning", "content-in-draw"]).contentInDraw)
    }

    @MainActor @Test("kept samples are appended to the file once flushed")
    func flush() async throws {
        let path = "/tmp/rl-timings-\(getpid())-\(UInt32.random(in: 0...UInt32.max)).jsonl"
        defer { unlink(path) }
        let timings = try #require(RemoteLayerResizeTimings.fromEnvironment(["CMUX_REMOTE_LAYER_TIMINGS": path], arguments: []))
        var sample = RemoteLayerResizeTimings.Sample()
        sample.read = 1
        timings.record(sample)
        timings.record(sample)
        #expect(!FileManager.default.fileExists(atPath: path))  // nothing written while the resize goes on
        timings.flush()
        timings.record(sample)
        timings.flush()
        var waited = 0
        while ((try? String(contentsOfFile: path, encoding: .utf8)) ?? "").split(separator: "\n").count < 3, waited < 100 {
            try await Task.sleep(for: .milliseconds(10))
            waited += 1
        }
        #expect(try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n").count == 3)
    }
    #endif
}

/// A helper on a socket, driven as cmux drives it. A helper makes a window, which needs the window server: without
/// one these skip.
@MainActor @Suite("Resize path with a helper", .serialized)
struct RemoteLayerResizePathHelperTests {
    final class Received: Sendable {
        let messages = OSAllocatedUnfairLock(initialState: [RemoteLayerMessage]())
        /// Each `resized` and `textState`, in the order cmux got them: "resized 500", "caret 498".
        var sizesAndCarets: [String] {
            messages.withLock { messages in
                messages.compactMap { message -> String? in
                    switch message {
                    case .resized(let resized): "resized \(Int(resized.width))"
                    case .textState(let state): "caret \(Int(state.caretX))"
                    default: nil
                    }
                }
            }
        }
        var resizedWidths: [Double] {
            messages.withLock { messages in
                messages.compactMap { message -> Double? in
                    if case .resized(let resized) = message { return resized.width }
                    return nil
                }
            }
        }
    }

    /// A helper listening at a fresh path, and cmux's end of a connection to it.
    static func connected(view: NSView = NSView(), onResize: @escaping (NSSize) -> Void = { _ in }) async throws
        -> (helper: RemoteLayerHelper, channel: RemoteLayerChannel, received: Received, path: String) {
        let path = "/tmp/rl-resize-\(getpid())-\(UInt32.random(in: 0...UInt32.max)).sock"
        let helper = RemoteLayerHelper(name: "resize-test", view: view)
        helper.onResize = onResize
        #expect(helper.start(listen: path))
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: Array(path.utf8))
            raw[path.utf8.count] = 0
        }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        #expect(connected == 0)
        let received = Received()
        let channel = RemoteLayerChannel(fd: fd, queue: DispatchQueue(label: "resize-test.cmux"),
                                         onMessage: { message in received.messages.withLock { $0.append(message) } }, onClose: { _ in })
        let geometry = RemoteLayerMessage.Geometry(width: 400, height: 300, screenX: 100, screenY: 100, scale: 2)
        channel.send(.hello(.init(geometry: geometry, appearance: .init(dark: true, background: "#000000", foreground: "#ffffff",
                                                                         accent: "#0a84ff"), focused: false, active: false)))
        try await until { received.resizedWidths == [400] }
        return (helper, channel, received, path)
    }

    /// A helper's window needs a screen. Without one the test does not run, and says so in the log: a test that passes
    /// without running looks like one that ran.
    static func hasScreen(_ function: String = #function) -> Bool {
        if !NSScreen.screens.isEmpty { return true }
        print("\(function): not run, no screen (NSScreen.screens is empty)")
        return false
    }

    static func until(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        var waited = 0
        while !condition(), waited < 300 {
            try await Task.sleep(for: .milliseconds(10))
            waited += 1
        }
        #expect(condition(), sourceLocation: sourceLocation)
    }

    /// Keeps the main thread busy until `condition` holds (at most 3 s), and then a little longer: the channel queues
    /// a message's delivery on the main queue right after counting it.
    static func block(until condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) {
        var waited = 0
        while !condition(), waited < 300 {
            usleep(10_000)
            waited += 1
        }
        #expect(condition(), sourceLocation: sourceLocation)
        usleep(50_000)
    }

    static func geometry(width: Double) -> RemoteLayerMessage {
        .geometry(.init(width: width, height: 300, screenX: 100, screenY: 100, scale: 2))
    }

    @Test func aConnectedHelperIsNeverNappedAndLetsGoWhenThePaneCloses() async throws {
        guard Self.hasScreen() else { return }
        let (helper, channel, _, path) = try await Self.connected()
        defer { unlink(path) }
        #expect(helper.holdsActivity)
        channel.close()
        try await Self.until { !helper.holdsActivity }
    }

    @Test func aBurstOfSizesIsDrawnOnceAtTheNewest() async throws {
        guard Self.hasScreen() else { return }
        let (helper, channel, received, path) = try await Self.connected()
        // The helper's channel holds it weakly (an app keeps its helper): kept here, or it is gone after `hello`.
        defer { withExtendedLifetime(helper) {}; channel.close(); unlink(path) }
        for width in [410.0, 420, 430] { channel.send(Self.geometry(width: width)) }
        // The main thread is busy while all three are read: it gets to them only together.
        Self.block(until: { helper.arrivals.waiting == 3 })
        try await Self.until { received.resizedWidths.last == 430 }
        #expect(received.resizedWidths == [400, 430])
    }

    @Test func theNewestSizeIsDrawnInTheTurnThatDeliversIt() async throws {
        guard Self.hasScreen() else { return }
        let order = OSAllocatedUnfairLock(initialState: [String]())
        let (helper, channel, received, path) = try await Self.connected { size in
            if size.width == 500 { order.withLock { $0.append("drawn") } }
        }
        defer { withExtendedLifetime(helper) {}; channel.close(); unlink(path) }
        channel.send(Self.geometry(width: 500))
        // The main thread is busy while the geometry is read, so its delivery is queued first; then other work is.
        Self.block(until: { helper.arrivals.waiting == 1 })
        DispatchQueue.main.async { order.withLock { $0.append("queued after") } }
        try await Self.until { received.resizedWidths.last == 500 && order.withLock { $0.count } == 2 }
        // Drawn in the delivery's turn, not a turn later behind the work queued after it.
        #expect(order.withLock { $0 } == ["drawn", "queued after"])
    }

    @Test func whatChangedWithASizeIsSentAfterItsCommit() async throws {
        guard Self.hasScreen() else { return }
        let (helper, channel, received, path) = try await Self.connected(view: CaretAtTheRightEdge())
        defer { withExtendedLifetime(helper) {}; channel.close(); unlink(path) }
        try await Self.until { received.sizesAndCarets.contains("caret 398") }
        channel.send(Self.geometry(width: 500))
        try await Self.until { received.sizesAndCarets.contains("caret 498") }
        // The caret moved with the size (its place can lay text out): measured and sent once the commit is out, never
        // inside the draw, which has the fence's deadline.
        let order = received.sizesAndCarets
        let resized = try #require(order.firstIndex(of: "resized 500"))
        let caret = try #require(order.firstIndex(of: "caret 498"))
        #expect(resized < caret, "\(order)")
    }
}

/// A text view whose caret is at its right edge: its text state changes with its width.
private final class CaretAtTheRightEdge: NSView, @preconcurrency NSTextInputClient {
    override var acceptsFirstResponder: Bool { true }
    func insertText(_ string: Any, replacementRange: NSRange) {}
    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {}
    func unmarkText() {}
    func selectedRange() -> NSRange { NSRange(location: 0, length: 0) }
    func markedRange() -> NSRange { NSRange(location: NSNotFound, length: 0) }
    func hasMarkedText() -> Bool { false }
    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? { nil }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }
    func characterIndex(for point: NSPoint) -> Int { 0 }
    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        guard let window else { return .zero }
        return window.convertToScreen(convert(NSRect(x: bounds.width - 2, y: 10, width: 2, height: 14), to: nil))
    }
}
