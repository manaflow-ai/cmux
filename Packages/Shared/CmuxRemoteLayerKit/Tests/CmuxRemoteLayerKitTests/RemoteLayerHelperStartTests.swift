import AppKit
import Darwin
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
}
