import AppKit
import CmuxRemoteLayerWire
import Darwin
import Testing
@testable import CmuxRemoteLayerKit

/// The helper names its context only once the pane's size is drawn and committed. 2026-12-17: a map helper opened in
/// a tab showed small in the pane's corner for 4 frames. It had run at its own 400 x 300 until cmux said hello, and
/// the layout inside its first resize named the context before that resize's commit, so cmux showed the old picture.
/// A helper makes a window, which needs the window server: without one this skips.
@MainActor @Suite(.serialized)
struct RemoteLayerFirstContextTests {
    @Test func theContextIsNamedAfterThePanesSizeIsDrawn_neverBeforeHello() async throws {
        guard !NSScreen.screens.isEmpty else { return }
        let path = "/tmp/rlp-first-\(getpid()).sock"
        defer { unlink(path) }
        let helper = RemoteLayerHelper(name: "first-context-test", view: NSView())
        #expect(helper.start(listen: path))
        let fd = try RemoteLayerListenerTests.ListeningSocket.connect(to: path)
        defer { Darwin.close(fd) }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        var data = Data()

        var types = await Self.types(from: fd, into: &data, until: "ready")
        #expect(types.first == "ready")
        // The view changed while no pane's size is known (a tab opened unselected): no context of the helper's own size.
        helper.contentDidChange()
        let hello = RemoteLayerMessage.Hello(geometry: .init(width: 640, height: 480, screenX: 100, screenY: 100, scale: 2),
                                             appearance: .init(dark: true, background: "#101010", foreground: "#f0f0f0", accent: "#3080ff"),
                                             focused: false, active: false, canvas: true)
        let sent = RemoteLayerFraming.encode(.hello(hello)).withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        #expect(sent > 0)

        types = await Self.types(from: fd, into: &data, until: "context")
        let resized = try #require(types.firstIndex(of: "resized"))
        #expect(Self.lines(data).contains { $0["t"] as? String == "resized" && $0["width"] as? Double == 640 && $0["height"] as? Double == 480 })
        // A test process whose window has no Core Animation context names none; one that does names it after `resized`.
        if let context = types.firstIndex(of: "context") { #expect(resized < context) }
        withExtendedLifetime(helper) {}
    }

    static func lines(_ data: Data) -> [[String: Any]] {
        data.split(separator: UInt8(ascii: "\n")).compactMap { (try? JSONSerialization.jsonObject(with: Data($0))) as? [String: Any] }
    }

    /// The types of the lines read from `fd` so far, once one of type `stop` arrived or 5 seconds passed; the main
    /// queue runs between reads (the helper reads and writes on it).
    static func types(from fd: Int32, into data: inout Data, until stop: String) async -> [String] {
        let deadline = Date().addingTimeInterval(5)
        var types: [String] = []
        while Date() < deadline, !types.contains(stop) {
            try? await Task.sleep(for: .milliseconds(20)) // test: polls a socket, with a deadline
            var buffer = [UInt8](repeating: 0, count: 65_536)
            let count = read(fd, &buffer, buffer.count)
            if count > 0 { data.append(contentsOf: buffer[0..<count]) }
            types = lines(data).compactMap { $0["t"] as? String }
        }
        return types
    }
}
