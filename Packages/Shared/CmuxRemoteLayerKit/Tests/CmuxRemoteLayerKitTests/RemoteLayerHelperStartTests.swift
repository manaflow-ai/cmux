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
}
