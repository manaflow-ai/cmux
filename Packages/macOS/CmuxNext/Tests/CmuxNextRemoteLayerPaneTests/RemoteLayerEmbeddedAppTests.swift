@testable import CmuxNextRemoteLayerPane
import Darwin
import Foundation
import Testing

/// Another cmux as this one's helper (``RemoteLayerEmbeddedApp``): it starts listening on a socket, and cmux reaches it
/// there as its own code, without the approval card; cmux never launches itself as a helper.
@Suite(.serialized)
nonisolated struct RemoteLayerEmbeddedAppTests {
    @Test func theListenArgumentTakesAnAbsolutePath() {
        let flag = RemoteLayerEmbeddedApp.listenArgument
        #expect(RemoteLayerEmbeddedApp.listenPath(in: ["cmux", flag, "/tmp/embedded.sock"]) == "/tmp/embedded.sock")
        #expect(RemoteLayerEmbeddedApp.listenPath(in: ["cmux", flag, "embedded.sock"]) == nil)
        #expect(RemoteLayerEmbeddedApp.listenPath(in: ["cmux", flag]) == nil)
        #expect(RemoteLayerEmbeddedApp.listenPath(in: ["cmux"]) == nil)
    }

    @Test func ownCodeIsTheSampleAndThisAppItself() throws {
        let bundle = Bundle.main
        let own = RemoteLayerPanes.ownCode(in: bundle)
        #expect(own.contains(RemoteLayerPanes.sample(in: bundle.bundleURL).path))
        #expect(own.contains(bundle.bundleURL.path))
        #expect(own.contains(try #require(bundle.executablePath)))
    }

    /// A process listening on a socket, read as code by the kernel's audit token for it: this test process stands in
    /// for another cmux. Its code is not added, so it gets the card, unless it is cmux's own code.
    @Test func cmuxsOwnCodeIsReachedByItsSocketWithoutTheCard() async throws {
        let path = "/tmp/rlp-own-\(getpid()).sock"
        let listener = try Self.listen(at: path)
        defer {
            Darwin.close(listener)
            unlink(path)
        }
        let me = try RemoteLayerCode.process(getpid()).get().signer.path
        let approvals = RemoteLayerHelperApprovals(storage: .memory())
        let other = RemoteLayerHelperLauncher(running: RemoteLayerHelperPIDs(), approvals: approvals)
        await #expect(throws: RemoteLayerHelperLauncher.Failure.self) { _ = try await other.start(.attach(socket: path)) }
        let own = RemoteLayerHelperLauncher(running: RemoteLayerHelperPIDs(), approvals: approvals, ownCode: [me])
        let handle = try await own.start(.attach(socket: path))
        Darwin.close(handle.fd)
        #expect(handle.preview == nil)
        // Its tab's icon is the app of the code that listens, read as the card reads it.
        #expect(handle.app == RemoteLayerHelperLook.app(containing: me))
    }

    /// `remoteLayer.open` checks a socket's helper before it attaches it (`helpers.check`), and that check takes cmux's
    /// own code as the attach does: an embedded cmux asks nothing. It once read every socket's listener as code to
    /// add, so the card showed for another cmux and the pane never ran (fleet measurement, 2026-12-15).
    @MainActor @Test func theSocketCheckTakesCmuxsOwnCodeAsAdded() async throws {
        let path = "/tmp/rlp-check-\(getpid()).sock"
        let listener = try Self.listen(at: path)
        defer {
            Darwin.close(listener)
            unlink(path)
        }
        let me = try RemoteLayerCode.process(getpid()).get().signer.path
        let other = await RemoteLayerPanes(approvals: RemoteLayerHelperApprovals(storage: .memory())).check(socket: path)
        #expect(!other.isAdded)
        let own = await RemoteLayerPanes(approvals: RemoteLayerHelperApprovals(storage: .memory()), ownCode: [me]).check(socket: path)
        #expect(own.own)
        #expect(own.isAdded)
    }

    /// Launched, a cmux starts as a whole second cmux beside this one (its launch drops the helper's socket variable),
    /// never as its helper: it is refused before anything starts.
    @Test func cmuxNeverLaunchesItselfAsAHelper() async throws {
        let executable = try #require(Bundle.main.executablePath)
        let launcher = RemoteLayerHelperLauncher(running: RemoteLayerHelperPIDs(), approvals: RemoteLayerHelperApprovals(storage: .memory()),
                                                 ownCode: RemoteLayerPanes.ownCode(in: .main))
        await #expect(throws: RemoteLayerHelperLauncher.Failure.thisApp(executable)) {
            _ = try await launcher.start(.launch(path: executable, arguments: []))
        }
    }

    static func listen(at path: String) throws -> Int32 {
        unlink(path)
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: Array(path.utf8))
            raw[path.utf8.count] = 0
        }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard fd >= 0, bound == 0, Darwin.listen(fd, 4) == 0 else { throw POSIXError(.EADDRINUSE) }
        return fd
    }
}
