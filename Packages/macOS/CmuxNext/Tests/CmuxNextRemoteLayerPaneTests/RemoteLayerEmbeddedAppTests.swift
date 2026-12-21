@testable import CmuxNextRemoteLayerPane
import Darwin
import Foundation
import Testing

/// Another cmux as this one's helper (``RemoteLayerEmbeddedApp``): it starts listening on a socket, and cmux reaches it
/// there as its own code, by its signature (``RemoteLayerOwnCode``), without the approval card when it runs with the
/// hardened runtime (without it the card asks: RemoteLayerOwnCodeUnhardenedTests); the socket takes only this app's
/// code; cmux never launches itself as a helper. This test process stands in for that other cmux, and the tests of
/// reaching it follow whether the test process runs with the hardened runtime.
@Suite(.serialized)
nonisolated struct RemoteLayerEmbeddedAppTests {
    @Test func theListenArgumentTakesAnAbsolutePath() {
        let flag = RemoteLayerEmbeddedApp.listenArgument
        #expect(RemoteLayerEmbeddedApp.listenPath(in: ["cmux", flag, "/tmp/embedded.sock"]) == "/tmp/embedded.sock")
        #expect(RemoteLayerEmbeddedApp.listenPath(in: ["cmux", flag, "embedded.sock"]) == nil)
        #expect(RemoteLayerEmbeddedApp.listenPath(in: ["cmux", flag]) == nil)
        #expect(RemoteLayerEmbeddedApp.listenPath(in: ["cmux"]) == nil)
    }

    /// cmux's own code is this app's signature (and its sample's), read from the running process: not any code at a
    /// path cmux's own once was.
    @Test func ownCodeIsThisAppBySignature() throws {
        let own = RemoteLayerOwnCode.of(.main)
        let me = try RemoteLayerCode.process(getpid()).get()
        #expect(own.owns(me, launched: true))
        #expect(own.owns(me) == me.hardenedRuntime)
        #expect(own.isThisApp(me))
        #expect(!own.owns(try RemoteLayerCode.file("/bin/sleep").get()))
        #expect(!RemoteLayerOwnCode.none.owns(me))
    }

    /// A helper cmux carries is its own as the file cmux is about to start, from where cmux runs; a copy of that file
    /// at another path is code like any other, though its signature is the same. It was once own wherever its file was.
    @Test func ownCodeIsTheSignatureAndWhereCmuxRunsFrom() throws {
        let own = RemoteLayerOwnCode(helpers: [try RemoteLayerCode.file("/bin/sleep").get().signer])
        #expect(own.owns(try RemoteLayerCode.file("/bin/sleep").get(), launched: true))
        let copy = try RemoteLayerCode.file(try Self.copy("/bin/sleep")).get()
        #expect(!own.owns(copy, launched: true))
        #expect(!own.owns(copy))
        #expect(!own.isThisApp(copy))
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
        let me = try RemoteLayerCode.process(getpid()).get().signer
        let approvals = RemoteLayerHelperApprovals(storage: .memory())
        let other = RemoteLayerHelperLauncher(running: RemoteLayerHelperPIDs(), approvals: approvals)
        await #expect(throws: RemoteLayerHelperLauncher.Failure.self) { _ = try await other.start(.attach(socket: path)) }
        // Own code that is other code's signature (another program's) does not cover the listener.
        let someoneElse = RemoteLayerHelperLauncher(running: RemoteLayerHelperPIDs(), approvals: approvals,
                                                    ownCode: RemoteLayerOwnCode(helpers: [try RemoteLayerCode.file("/usr/bin/true").get().signer]))
        await #expect(throws: RemoteLayerHelperLauncher.Failure.self) { _ = try await someoneElse.start(.attach(socket: path)) }
        let own = RemoteLayerHelperLauncher(running: RemoteLayerHelperPIDs(), approvals: approvals, ownCode: RemoteLayerOwnCode(app: [me]))
        guard try RemoteLayerCode.process(getpid()).get().hardenedRuntime else {
            // A running cmux without the hardened runtime is code like any other: the card asks (here, refused).
            await #expect(throws: RemoteLayerHelperLauncher.Failure.self) { _ = try await own.start(.attach(socket: path)) }
            return
        }
        let handle = try await own.start(.attach(socket: path))
        Darwin.close(handle.fd)
        #expect(handle.preview == nil)
        // Its tab's icon is the app of the code that listens, read as the card reads it.
        #expect(handle.app == RemoteLayerHelperLook.app(containing: me.path))
    }

    /// `remoteLayer.open` checks a socket's helper before it attaches it (`helpers.check`), and that check takes cmux's
    /// own code as the attach does, by its signature: an embedded cmux asks nothing. It once read every socket's
    /// listener as code to add, so the card showed for another cmux and the pane never ran (fleet measurement,
    /// 2026-12-15).
    @MainActor @Test func theSocketCheckTakesCmuxsOwnCodeAsAdded() async throws {
        let path = "/tmp/rlp-check-\(getpid()).sock"
        let listener = try Self.listen(at: path)
        defer {
            Darwin.close(listener)
            unlink(path)
        }
        let me = try RemoteLayerCode.process(getpid()).get().signer
        let other = await RemoteLayerPanes(approvals: RemoteLayerHelperApprovals(storage: .memory())).check(socket: path)
        #expect(!other.isAdded)
        let someoneElse = RemoteLayerOwnCode(helpers: [try RemoteLayerCode.file("/usr/bin/true").get().signer])
        let notOwn = await RemoteLayerPanes(approvals: RemoteLayerHelperApprovals(storage: .memory()), ownCode: someoneElse).check(socket: path)
        #expect(!notOwn.own)
        #expect(!notOwn.isAdded)
        let own = await RemoteLayerPanes(approvals: RemoteLayerHelperApprovals(storage: .memory()), ownCode: RemoteLayerOwnCode(app: [me]))
            .check(socket: path)
        #expect(other.json["own"] as? Bool == false)
        guard try RemoteLayerCode.process(getpid()).get().hardenedRuntime else {
            // A running cmux without the hardened runtime is code like any other: `remoteLayer.open` asks.
            #expect(!own.own && !own.isAdded)
            return
        }
        #expect(own.own)
        #expect(own.isAdded)
        // Its reply says it is cmux's own and who signed it: it once said `"signed": false` for own code, which is
        // signed (fleet measurement, 2026-12-15).
        #expect(own.signer == me)
        #expect(own.json["own"] as? Bool == true)
        #expect(own.json["signed"] as? Bool == true)
        #expect(own.json["identifier"] as? String == me.identifier)
        #expect(own.json["next"] == nil)
        #expect(other.json["own"] as? Bool == false)
    }

    /// The embedded cmux's socket takes only a process whose running code is this app's
    /// (``RemoteLayerEmbeddedApp/admits(_:ownCode:)``), by the kernel's audit token of the process that connected: this
    /// test process stands in for the cmux that shows it. It once took any process of the person's (`getpeereid` alone),
    /// which then saw and drove all of this cmux.
    @Test func theEmbeddedSocketTakesOnlyThisAppsCode() throws {
        let path = "/tmp/rlp-host-\(getpid()).sock"
        let listener = try Self.listen(at: path)
        defer {
            Darwin.close(listener)
            unlink(path)
        }
        let me = try RemoteLayerCode.process(getpid()).get().signer
        let own = RemoteLayerOwnCode(app: [me])

        let client = try RemoteLayerHelperLauncher.connect(socket: path)
        defer { Darwin.close(client) }
        let fromMe = try Self.accept(listener)
        defer { Darwin.close(fromMe) }
        let myToken = try #require(RemoteLayerHelperLauncher.peerToken(fromMe))
        #expect(RemoteLayerEmbeddedApp.admits(myToken, ownCode: own))
        #expect(!RemoteLayerEmbeddedApp.admits(myToken, ownCode: .none))
        // A helper cmux carries never shows a cmux: only this app does.
        #expect(!RemoteLayerEmbeddedApp.admits(myToken, ownCode: RemoteLayerOwnCode(helpers: [me])))

        // Any other program of the person's: `nc`.
        let nc = Process()
        nc.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
        nc.arguments = ["-U", path]
        nc.standardInput = Pipe()
        try nc.run()
        defer {
            nc.terminate()
            nc.waitUntilExit()
        }
        let fromOther = try Self.accept(listener)
        defer { Darwin.close(fromOther) }
        let otherToken = try #require(RemoteLayerHelperLauncher.peerToken(fromOther))
        #expect(!RemoteLayerEmbeddedApp.admits(otherToken, ownCode: own))
    }

    /// Launched, a cmux starts as a whole second cmux beside this one (its launch drops the helper's socket variable),
    /// never as its helper: it is refused before anything starts.
    @Test func cmuxNeverLaunchesItselfAsAHelper() async throws {
        let executable = try #require(Bundle.main.executablePath)
        let launcher = RemoteLayerHelperLauncher(running: RemoteLayerHelperPIDs(), approvals: RemoteLayerHelperApprovals(storage: .memory()),
                                                 ownCode: .of(.main))
        await #expect(throws: RemoteLayerHelperLauncher.Failure.thisApp(executable)) {
            _ = try await launcher.start(.launch(path: executable, arguments: []))
        }
    }

    /// A copy of the file at `path` in a folder of its own.
    static func copy(_ path: String) throws -> String {
        let folder = FileManager.default.temporaryDirectory.appending(path: "rlp-own-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let copy = folder.appending(path: (path as NSString).lastPathComponent).path
        try FileManager.default.copyItem(atPath: path, toPath: copy)
        return copy
    }

    /// The next connection to `listener`, waiting up to 10 seconds for one.
    static func accept(_ listener: Int32) throws -> Int32 {
        var ready = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
        guard poll(&ready, 1, 10_000) == 1 else { throw POSIXError(.ETIMEDOUT) }
        let fd = Darwin.accept(listener, nil, nil)
        guard fd >= 0 else { throw POSIXError(.ECONNABORTED) }
        return fd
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
