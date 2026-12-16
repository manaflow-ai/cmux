import AppKit
import Darwin
import os
import Testing
@testable import CmuxRemoteLayerKit

/// ``RemoteLayerHelper/start(listen:)``: ``RemoteLayerHelper/run()`` without the event loop, for an app that runs its
/// own (another cmux as a helper). A helper makes a window, which needs the window server: without one these skip.
@MainActor @Suite(.serialized)
struct RemoteLayerHelperStartTests {
    @Test func withNothingToReachItStartsNothing() {
        guard !NSScreen.screens.isEmpty else { return }
        let helper = RemoteLayerHelper(name: "start-test", view: NSView())
        // No CMUX_REMOTE_LAYER_FD, CMUX_REMOTE_LAYER_LISTEN or --listen in a test run, and no path given.
        #expect(!helper.start())
    }

    @Test func itListensAtThePathItIsGiven_onlyForThisUser() {
        guard !NSScreen.screens.isEmpty else { return }
        let path = "/tmp/rlp-start-\(getpid()).sock"
        defer { unlink(path) }
        let helper = RemoteLayerHelper(name: "start-test", view: NSView())
        #expect(helper.start(listen: path))
        var info = stat()
        #expect(stat(path, &info) == 0)
        #expect(info.st_mode & S_IFMT == S_IFSOCK)
        #expect(info.st_mode & 0o777 == 0o600)
    }

    /// Listening with an admission (an embedded cmux's own code), a connection the admission refuses is closed and never
    /// connects the helper; one it admits does, and gets `ready`. Without one it took any process of this user.
    @Test func itClosesAConnectionItsAdmissionRefuses() async throws {
        guard !NSScreen.screens.isEmpty else { return }
        let path = "/tmp/rlp-admit-\(getpid()).sock"
        defer { unlink(path) }
        let admit = OSAllocatedUnfairLock(initialState: false)
        let helper = RemoteLayerHelper(name: "admit-test", view: NSView())
        var connections: [Bool] = []
        helper.onConnection = { connections.append($0) }
        let started = helper.start(listen: path, admitting: { _ in admit.withLock { $0 } })
        #expect(started)

        let refused = try RemoteLayerListenerTests.ListeningSocket.connect(to: path)
        defer { Darwin.close(refused) }
        #expect(try await RemoteLayerListenerTests.readWhenReady(refused) == 0)
        #expect(connections.isEmpty)

        admit.withLock { $0 = true }
        let admitted = try RemoteLayerListenerTests.ListeningSocket.connect(to: path)
        defer { Darwin.close(admitted) }
        #expect(try await RemoteLayerListenerTests.readWhenReady(admitted) > 0)
        #expect(connections == [true])
    }

    /// 2026-12-15 app campaign: an app set its tab's title before `run()`, when no pane was connected, and the title
    /// was dropped; the tab kept the helper's name. The title now goes to each pane that connects, right after `ready`.
    @Test func aTitleSetBeforeAPaneConnectsReachesIt() async {
        guard !NSScreen.screens.isEmpty else { return }
        let path = "/tmp/rlp-title-\(getpid()).sock"
        defer { unlink(path) }
        let helper = RemoteLayerHelper(name: "title-test", view: NSView())
        helper.setTitle("Draft Bug Report")
        #expect(helper.start(listen: path))
        let lines = await Self.firstLines(from: path, until: "title")
        let types = lines.compactMap { $0["t"] as? String }
        #expect(types.first == "ready")
        #expect(lines.contains { $0["t"] as? String == "title" && $0["text"] as? String == "Draft Bug Report" })
    }

    /// Connects to a helper listening at `path` and reads its lines (as JSON objects) until one of type `stop` arrives
    /// or 5 seconds pass, letting the main queue run between reads (the helper accepts and writes on it).
    static func firstLines(from path: String, until stop: String) async -> [[String: Any]] {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(fd) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard connected == 0 else { return [] }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        var data = Data()
        var lines: [[String: Any]] = []
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline, !lines.contains(where: { $0["t"] as? String == stop }) {
            try? await Task.sleep(for: .milliseconds(20))
            var buffer = [UInt8](repeating: 0, count: 65_536)
            let count = read(fd, &buffer, buffer.count)
            if count > 0 { data.append(contentsOf: buffer[0..<count]) }
            lines = data.split(separator: UInt8(ascii: "\n")).compactMap {
                (try? JSONSerialization.jsonObject(with: Data($0))) as? [String: Any]
            }
        }
        return lines
    }
}
