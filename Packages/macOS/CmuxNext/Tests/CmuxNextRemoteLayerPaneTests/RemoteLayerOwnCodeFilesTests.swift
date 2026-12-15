@testable import CmuxNextRemoteLayerPane
import Darwin
import Foundation
import Testing

/// cmux's own code with the hardened runtime is its own only while its files are all as its signature seals them
/// (``RemoteLayerCode/filesAreIntact()``). cmux's Release and Nightly builds turn library validation off
/// (`com.apple.security.cs.disable-library-validation`), so a copy of one at another path, with one framework swapped for
/// a library signed on this Mac, runs that library under cmux's signature: the check of the running process covers its
/// executable alone. It was shown as cmux's own code, without the card (reproduced on a Mac, 2026-12-15).
///
/// The app here is that shape, made for the test: an executable that loads a library from its Frameworks folder,
/// signed ad hoc with the hardened runtime and that entitlement, listening on a socket and writing the library's
/// answer to whoever connects (or connecting to one and writing it there, as a cmux showing an embedded one).
@Suite(.serialized)
nonisolated struct RemoteLayerOwnCodeFilesTests {
    @Test func aCopyOfOwnCodeWithASwappedFrameworkIsNotOwnCode() async throws {
        let app = try ReproApp.make()
        let own = RemoteLayerOwnCode(app: [try RemoteLayerCode.file(app.original).get().signer])
        let approvals = RemoteLayerHelperApprovals(storage: .memory())
        let launcher = RemoteLayerHelperLauncher(running: RemoteLayerHelperPIDs(), approvals: approvals, ownCode: own)

        // The app itself, running with the hardened runtime: cmux's own, shown without the card.
        let genuine = try await app.start(app.original)
        defer { genuine.stop() }
        let genuineHandle = try await launcher.start(.attach(socket: genuine.socket))
        #expect(Self.answer(genuineHandle.fd) == "value=1")
        Darwin.close(genuineHandle.fd)
        #expect(genuineHandle.preview == nil)

        // The copy, its framework swapped: the swapped library runs, and the process passes the check of what runs, as
        // the app (its executable is the app's).
        let copy = try app.swappedCopy()
        let swapped = try await app.start(copy)
        defer { swapped.stop() }
        let fd = try RemoteLayerHelperLauncher.connect(socket: swapped.socket)
        defer { Darwin.close(fd) }
        #expect(Self.answer(fd) == "value=666")
        let code = try RemoteLayerHelperLauncher.listenerCode(fd).get()
        #expect(code.hardenedRuntime)
        #expect(own.isThisApp(code))
        // Its files are not what the app's signature seals: not cmux's own, so the attach asks the person (refused here,
        // since no one is asked), and a read of the copy's files fails outright.
        #expect(!code.filesAreIntact())
        #expect(!own.owns(code))
        await #expect(throws: RemoteLayerHelperLauncher.Failure.self) { _ = try await launcher.start(.attach(socket: swapped.socket)) }
        #expect(throws: RemoteLayerSignatureProblem.self) { _ = try RemoteLayerCode.file(copy).get() }

        // The app's own library put back while the copy runs: its files check, and the swapped library still runs.
        // Only library validation, which the kernel applies as each library loads, would close this.
        try app.restore(copy)
        let restored = try RemoteLayerHelperLauncher.listenerCode(fd).get()
        withKnownIssue("a framework put back after the copy started is not seen; only library validation closes it") {
            #expect(!own.owns(restored))
        }
    }

    /// The socket of a cmux embedded as another's helper takes the app's own code connecting, never a copy of it with a
    /// framework swapped (``RemoteLayerEmbeddedApp/admits(_:ownCode:)``): that copy would see and drive all of it.
    @Test func anEmbeddedCmuxTakesTheAppButNotACopyWithASwappedFramework() throws {
        let app = try ReproApp.make()
        let own = RemoteLayerOwnCode(app: [try RemoteLayerCode.file(app.original).get().signer])
        let path = "/tmp/rlp-repro-host-\(getpid()).sock"
        let listener = try RemoteLayerEmbeddedAppTests.listen(at: path)
        defer {
            Darwin.close(listener)
            unlink(path)
        }

        let genuine = try app.connect(app.original, to: path)
        defer { genuine.stop() }
        let fromGenuine = try RemoteLayerEmbeddedAppTests.accept(listener)
        defer { Darwin.close(fromGenuine) }
        #expect(Self.answer(fromGenuine) == "value=1")
        #expect(RemoteLayerEmbeddedApp.admits(try #require(RemoteLayerHelperLauncher.peerToken(fromGenuine)), ownCode: own))

        let swapped = try app.connect(try app.swappedCopy(), to: path)
        defer { swapped.stop() }
        let fromSwapped = try RemoteLayerEmbeddedAppTests.accept(listener)
        defer { Darwin.close(fromSwapped) }
        #expect(Self.answer(fromSwapped) == "value=666")
        #expect(!RemoteLayerEmbeddedApp.admits(try #require(RemoteLayerHelperLauncher.peerToken(fromSwapped)), ownCode: own))
    }

    /// Without the hardened runtime (a DEV build, this test process), dyld takes `DYLD_INSERT_LIBRARIES` with every
    /// file intact: own code's files are not checked there. With it, the kernel's status word says so; a file's flags
    /// say what it asks.
    @Test func theHardenedRuntimeIsReadAsTheKernelRunsTheProcess() throws {
        let app = try ReproApp.make()
        #expect(try RemoteLayerCode.file(app.original).get().hardenedRuntime)
        #expect(!(try RemoteLayerCode.file(app.plain).get().hardenedRuntime))
        // Apple's own `sleep`: its signature asks for nothing, the kernel runs platform code hardened.
        let sleep = Process()
        sleep.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleep.arguments = ["30"]
        try sleep.run()
        defer {
            sleep.terminate()
            sleep.waitUntilExit()
        }
        #expect(try RemoteLayerCode.process(sleep.processIdentifier).get().hardenedRuntime)
        #expect(try RemoteLayerCode.process(sleep.processIdentifier).get().filesAreIntact())
    }

    /// The line the app writes to a connection: its library's answer.
    static func answer(_ fd: Int32) -> String {
        var timeout = timeval(tv_sec: 10, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var bytes: [UInt8] = []
        var byte: UInt8 = 0
        while bytes.count < 64, Darwin.read(fd, &byte, 1) == 1, byte != UInt8(ascii: "\n") { bytes.append(byte) }
        return String(decoding: bytes, as: UTF8.self)
    }
}

/// An app the shape of cmux's Release build where it matters here: built and signed in a folder of its own.
nonisolated struct ReproApp {
    /// The app (`Repro.app`), signed ad hoc with the hardened runtime and library validation off.
    let original: String
    /// The same app signed without the hardened runtime, as a DEV build is.
    let plain: String
    let folder: URL

    /// A running copy of the app, listening at ``socket``.
    nonisolated final class Running {
        let socket: String
        private let process: Process

        init(socket: String, process: Process) {
            self.socket = socket
            self.process = process
        }

        func stop() {
            process.terminate()
            process.waitUntilExit()
            unlink(socket)
        }
    }

    static let host = """
        #include <stdio.h>
        #include <string.h>
        #include <sys/socket.h>
        #include <sys/un.h>
        #include <unistd.h>
        int lib_value(void);
        int main(int argc, char **argv) {
          if (argc < 2) return 64;
          int s = socket(AF_UNIX, SOCK_STREAM, 0);
          struct sockaddr_un a = {0};
          a.sun_family = AF_UNIX;
          strncpy(a.sun_path, argv[1], sizeof(a.sun_path) - 1);
          char line[32];
          if (argc > 2) {
            if (connect(s, (struct sockaddr *)&a, sizeof a) != 0) return 71;
            int n = snprintf(line, sizeof line, "value=%d\\n", lib_value());
            write(s, line, n);
            char b[64];
            while (read(s, b, sizeof b) > 0) {}
            return 0;
          }
          unlink(argv[1]);
          if (bind(s, (struct sockaddr *)&a, sizeof a) != 0 || listen(s, 4) != 0) return 71;
          for (;;) {
            int c = accept(s, 0, 0);
            if (c < 0) continue;
            int n = snprintf(line, sizeof line, "value=%d\\n", lib_value());
            write(c, line, n);
            char b[64];
            while (read(c, b, sizeof b) > 0) {}
            close(c);
          }
        }
        """

    static func make() throws -> ReproApp {
        let folder = FileManager.default.temporaryDirectory.appending(path: "rlp-repro-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let files: [(String, String)] = [("host.c", host), ("lib.c", "int lib_value(void) { return 1; }\n"),
                                         ("evil.c", "int lib_value(void) { return 666; }\n")]
        for (name, text) in files { try Data(text.utf8).write(to: folder.appending(path: name)) }
        let entitlements = ["com.apple.security.cs.disable-library-validation": true]
        try PropertyListSerialization.data(fromPropertyList: entitlements, format: .xml, options: 0)
            .write(to: folder.appending(path: "app.entitlements"))
        let path = { (name: String) in folder.appending(path: name).path }
        try run("/usr/bin/xcrun", ["clang", "-dynamiclib", "-o", path("libLib.dylib"), path("lib.c"), "-install_name", "@rpath/libLib.dylib"])
        try run("/usr/bin/xcrun", ["clang", "-dynamiclib", "-o", path("evil.dylib"), path("evil.c"), "-install_name", "@rpath/libLib.dylib"])
        try run("/usr/bin/xcrun", ["clang", path("host.c"), "-L", folder.path, "-lLib", "-Wl,-rpath,@executable_path/../Frameworks",
                                   "-o", path("host")])
        try run("/usr/bin/codesign", ["--force", "--sign", "-", path("evil.dylib")])
        let app = ReproApp(original: path("Repro.app"), plain: path("Plain.app"), folder: folder)
        try app.bundle(at: app.original, hardened: true)
        try app.bundle(at: app.plain, hardened: false)
        return app
    }

    /// The app at `bundle`: the executable, the library in its Frameworks folder, each signed.
    func bundle(at bundle: String, hardened: Bool) throws {
        let contents = URL(fileURLWithPath: bundle).appending(path: "Contents")
        let manager = FileManager.default
        try manager.createDirectory(at: contents.appending(path: "MacOS"), withIntermediateDirectories: true)
        try manager.createDirectory(at: contents.appending(path: "Frameworks"), withIntermediateDirectories: true)
        try manager.copyItem(at: folder.appending(path: "host"), to: contents.appending(path: "MacOS/host"))
        try manager.copyItem(at: folder.appending(path: "libLib.dylib"), to: contents.appending(path: "Frameworks/libLib.dylib"))
        let info = ["CFBundleIdentifier": "dev.cmux.test.repro", "CFBundleExecutable": "host", "CFBundlePackageType": "APPL"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: contents.appending(path: "Info.plist"))
        try Self.run("/usr/bin/codesign", ["--force", "--sign", "-", contents.appending(path: "Frameworks/libLib.dylib").path])
        let options = hardened ? ["--options", "runtime", "--entitlements", folder.appending(path: "app.entitlements").path] : []
        try Self.run("/usr/bin/codesign", ["--force", "--sign", "-"] + options + [bundle])
    }

    /// A copy of the app at another path, its library swapped for another signed on this Mac.
    func swappedCopy() throws -> String {
        let elsewhere = folder.appending(path: "elsewhere")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        let copy = elsewhere.appending(path: "Repro.app").path
        try FileManager.default.copyItem(atPath: original, toPath: copy)
        try replace(library: copy, with: folder.appending(path: "evil.dylib"))
        return copy
    }

    /// The app's own library back in `copy`.
    func restore(_ copy: String) throws {
        try replace(library: copy, with: URL(fileURLWithPath: original).appending(path: "Contents/Frameworks/libLib.dylib"))
    }

    private func replace(library bundle: String, with file: URL) throws {
        let library = URL(fileURLWithPath: bundle).appending(path: "Contents/Frameworks/libLib.dylib")
        try FileManager.default.removeItem(at: library)
        try FileManager.default.copyItem(at: file, to: library)
    }

    /// The app at `bundle` started, once it listens.
    func start(_ bundle: String) async throws -> Running {
        let socket = "/tmp/rlp-repro-\(getpid())-\(UUID().uuidString.prefix(8)).sock"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: bundle).appending(path: "Contents/MacOS/host")
        process.arguments = [socket]
        try process.run()
        try await RemoteLayerPaneSessionTests.until { access(socket, F_OK) == 0 }
        return Running(socket: socket, process: process)
    }

    /// The app at `bundle` started, connecting to `socket` (which listens).
    func connect(_ bundle: String, to socket: String) throws -> Running {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: bundle).appending(path: "Contents/MacOS/host")
        process.arguments = [socket, "connect"]
        try process.run()
        return Running(socket: socket, process: process)
    }

    @discardableResult
    static func run(_ path: String, _ arguments: [String]) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw CocoaError(.executableLoad, userInfo: [NSLocalizedDescriptionKey: "\(path) \(arguments)"]) }
        return process.terminationStatus
    }
}
