@testable import CmuxNextRemoteLayerPane
import Darwin
import Foundation
import Testing

/// An added helper shows without asking only when it is sealed (``RemoteLayerCode/sealed``): the kernel's status word
/// for its process says macOS keeps it to code its signer vouches for. The list keys on the signer, whose check covers
/// the executable alone; a helper whose process takes other libraries was shown as the helper the person added. Such a
/// helper is now shown only on the person's word for each start (``RemoteLayerHelperLauncher/Failure/notSealed(_:)``).
@Suite(.serialized)
nonisolated struct RemoteLayerSealedHelperTests {
    /// The status words read on a fleet Mac (macOS 27.2.1, 2026-12-15) from each kind of process.
    @Test func theKernelsStatusWordSaysWhetherAProcessIsSealed() {
        #expect(RemoteLayerCode.seals(status: 0x2201_1311))   // signed ad hoc with --options runtime: CS_FORCED_LV
        #expect(RemoteLayerCode.seals(status: 0x2601_1B11))   // Apple's /bin/sleep
        #expect(RemoteLayerCode.seals(status: 0x2201_2301))   // the hardened runtime and CS_REQUIRE_LV
        #expect(!RemoteLayerCode.seals(status: 0x2200_0201))  // signed ad hoc alone
        #expect(!RemoteLayerCode.seals(status: 0x2201_1301))  // the hardened runtime, library validation turned off
        #expect(!RemoteLayerCode.seals(status: 0x2201_0301))  // a team's, the same
        #expect(!RemoteLayerCode.seals(status: 0x2200_2301))  // CS_REQUIRE_LV without the hardened runtime
        #expect(!RemoteLayerCode.seals(status: 0x2201_1315))  // a debugger may attach (CS_GET_TASK_ALLOW)
        #expect(!RemoteLayerCode.seals(status: 0x3201_1311))  // one has (CS_DEBUGGED)
        // A Mac with System Integrity Protection off (a fleet EC2 Mac, macOS 27.0.1, 2026-12-16): the kernel holds no
        // process to library validation, Apple's own included, so none is sealed.
        #expect(!RemoteLayerCode.seals(status: 0x2601_0801))  // Apple's /bin/sleep
        #expect(!RemoteLayerCode.seals(status: 0x2201_0001))  // signed ad hoc with --options runtime
    }

    /// A file's signature says what its process will be, so a helper that would be refused is not started at all.
    @Test func aFilesSignatureSaysWhatItsProcessWillBe() {
        let runtime: UInt32 = 0x0001_0002
        #expect(RemoteLayerCode.seals(signatureFlags: runtime, entitlements: [:]))
        #expect(!RemoteLayerCode.seals(signatureFlags: 0x2, entitlements: [:]))
        #expect(!RemoteLayerCode.seals(signatureFlags: runtime, entitlements: ["com.apple.security.cs.disable-library-validation": true]))
        #expect(!RemoteLayerCode.seals(signatureFlags: runtime, entitlements: ["com.apple.security.get-task-allow": true]))
        #expect(RemoteLayerCode.seals(signatureFlags: runtime, entitlements: ["com.apple.security.cs.disable-library-validation": false]))
        #expect(RemoteLayerCode.seals(signatureFlags: 0, entitlements: [:], platform: true))
    }

    /// Built on this Mac and signed ad hoc: with the hardened runtime it is sealed, as a file and as the process that
    /// runs; without it, or with library validation turned off, it is not.
    @Test func aHelperSignedWithTheHardenedRuntimeIsSealed() async throws {
        let sealed = try Self.helper("sealed", options: ["--options", "runtime"])
        let plain = try Self.helper("plain", options: [])
        let lax = try Self.helper("lax", options: ["--options", "runtime"], disablesLibraryValidation: true)
        #expect(try RemoteLayerCode.file(sealed).get().sealed)
        #expect(!(try RemoteLayerCode.file(plain).get().sealed))
        #expect(!(try RemoteLayerCode.file(lax).get().sealed))
        #expect(try RemoteLayerCode.file("/bin/sleep").get().sealed)
        // Its process is sealed only where this Mac holds processes to library validation (not with SIP off).
        let enforced = try Self.thisMacSealsProcesses()
        for (path, expected) in [(sealed, true), (plain, false), (lax, false)] {
            let running = try await Self.listen(path)
            defer { running.stop() }
            #expect(try RemoteLayerOwnCodeFilesTests.listener(running.socket).sealed == (expected && enforced))
        }
    }

    /// A process may set `CS_REQUIRE_LV` on itself (`csops`'s `CS_OPS_SET_STATUS`) after it has loaded other code, and
    /// its status word then reads as sealed. A helper whose signature turns library validation off is still not sealed
    /// (review of #79207: one with a swapped library could set the flag in that library's initializer).
    @Test func aStatusWordAProcessTightenedItselfDoesNotSealIt() async throws {
        let tightened = try Self.helper("tightened", options: ["--options", "runtime"], disablesLibraryValidation: true, tightens: true)
        let running = try await Self.listen(tightened)
        defer { running.stop() }
        var status: UInt32 = 0
        #expect(remoteLayerTestCSOps(running.pid, 0, &status, MemoryLayout<UInt32>.size) == 0)
        // What the kernel's word alone says.
        #expect(RemoteLayerCode.seals(status: status))
        #expect(!(try RemoteLayerOwnCodeFilesTests.listener(running.socket).sealed))
        #expect(!(try RemoteLayerCode.process(running.pid).get().sealed))
    }

    /// Apple's own code by Apple's anchor alone: the platform identifier is a byte any signature can carry.
    @Test func aPlatformIdentifierCountsOnlyWithApplesAnchor() {
        #expect(RemoteLayerCode.isPlatform(identifier: 7) { true })
        #expect(!RemoteLayerCode.isPlatform(identifier: 7) { false })
        #expect(!RemoteLayerCode.isPlatform(identifier: 0) {
            Issue.record("the anchor is checked only for a platform identifier")
            return true
        })
        #expect(!RemoteLayerCode.isPlatform(identifier: nil) { true })
    }

    /// An added helper that is not sealed is neither started nor reached without the person's word for that start; with
    /// it, it is, and the word covers that helper's code alone. A sealed one needs none.
    @Test func anAddedHelperThatIsNotSealedNeedsThePersonsWordForEachStart() async throws {
        let plain = try Self.helper("plain", options: [])
        let signer = try RemoteLayerCode.file(plain).get().signer
        let approvals = RemoteLayerHelperApprovals(storage: .memory())
        await approvals.add(signer, name: "plain")
        let running = RemoteLayerHelperPIDs()
        let launcher = RemoteLayerHelperLauncher(running: running, approvals: approvals)
        let socket = "/tmp/rlp-sealed-\(getpid())-\(UUID().uuidString.prefix(8)).sock"
        defer { unlink(socket) }

        // Refused before it runs.
        try await Self.expectNotSealed { _ = try await launcher.start(.launch(path: plain, arguments: [socket])) }
        #expect(running.current.isEmpty)
        // Another helper's word is not this one's.
        let other = try RemoteLayerCode.file("/bin/sleep").get().signer
        try await Self.expectNotSealed { _ = try await launcher.start(.launch(path: plain, arguments: [socket]), once: other) }

        // On the person's word it starts, as the helper they added.
        let handle = try await launcher.start(.launch(path: plain, arguments: [socket]), once: signer)
        defer { Self.end(handle) }
        #expect(handle.preview == nil)
        #expect(running.current == [handle.pid])

        // Reached by its socket, it is asked about the same way.
        try await RemoteLayerPaneSessionTests.until { access(socket, F_OK) == 0 }
        try await Self.expectNotSealed { _ = try await launcher.start(.attach(socket: socket)) }
        let attached = try await launcher.start(.attach(socket: socket), once: signer)
        Darwin.close(attached.fd)

        // Sealed: no word needed. With System Integrity Protection off the kernel holds no process to library
        // validation, so a helper sealed by its signature is still asked about there.
        let sealed = try Self.helper("sealed", options: ["--options", "runtime"])
        await approvals.add(try RemoteLayerCode.file(sealed).get().signer, name: "sealed")
        let sealedSocket = socket + ".sealed"
        defer { unlink(sealedSocket) }
        if try Self.thisMacSealsProcesses() {
            let sealedHandle = try await launcher.start(.launch(path: sealed, arguments: [sealedSocket]))
            defer { Self.end(sealedHandle) }
            #expect(sealedHandle.preview == nil)
        } else {
            try await Self.expectNotSealed { _ = try await launcher.start(.launch(path: sealed, arguments: [sealedSocket])) }
        }
    }

    /// Whether this Mac's kernel holds processes to library validation, read from Apple's own `/bin/sleep` running:
    /// not with System Integrity Protection off (the fleet's EC2 Macs), where no process is sealed
    /// (``theKernelsStatusWordSaysWhetherAProcessIsSealed()``) and every added helper is asked about at each start.
    static func thisMacSealsProcesses() throws -> Bool {
        let sleep = Process()
        sleep.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleep.arguments = ["30"]
        try sleep.run()
        defer {
            sleep.terminate()
            sleep.waitUntilExit()
        }
        return try RemoteLayerCode.process(sleep.processIdentifier).get().sealed
    }

    @Test func aRefusalForCodeThatIsNotSealedIsABlockThePaneShows() throws {
        let signer = try RemoteLayerCode.file("/bin/sleep").get().signer
        let block = RemoteLayerHelperBlock(RemoteLayerHelperLauncher.Failure.notSealed(signer))
        #expect(block == .notSealed(signer))
        #expect(block?.code == "not_sealed")
        #expect(block?.signer == signer)
    }

    static func expectNotSealed(_ body: () async throws -> Void, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        do {
            try await body()
            Issue.record("it started", sourceLocation: sourceLocation)
        } catch let failure as RemoteLayerHelperLauncher.Failure {
            #expect(RemoteLayerHelperBlock(failure)?.code == "not_sealed", sourceLocation: sourceLocation)
        }
    }

    /// A started helper's socket closed, its process killed and reaped.
    static func end(_ handle: RemoteLayerHelperHandle) {
        Darwin.close(handle.fd)
        Darwin.kill(handle.pid, SIGKILL)
        var status: Int32 = 0
        while waitpid(handle.pid, &status, 0) < 0, errno == EINTR {}
    }

    /// A helper built on this Mac: one executable with no library of its own, which listens at the socket its first
    /// argument names, signed ad hoc with `options`.
    static func helper(_ name: String, options: [String], disablesLibraryValidation: Bool = false, tightens: Bool = false) throws -> String {
        let folder = FileManager.default.temporaryDirectory.appending(path: "rlp-sealed-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let path = { (file: String) in folder.appending(path: file).path }
        try Data(ReproApp.host.utf8).write(to: folder.appending(path: "host.c"))
        try Data("int lib_value(void) { return 1; }\n".utf8).write(to: folder.appending(path: "lib.c"))
        var sources = [path("host.c"), path("lib.c")]
        if tightens {
            // Sets CS_REQUIRE_LV on its own process before main, as a library's initializer could.
            try Data("""
                #include <unistd.h>
                int csops(pid_t pid, unsigned int ops, void *useraddr, size_t usersize);
                __attribute__((constructor)) static void tighten(void) {
                  unsigned int flags = 0x2000;
                  csops(getpid(), 9, &flags, sizeof flags);
                }
                """.utf8).write(to: folder.appending(path: "tighten.c"))
            sources.append(path("tighten.c"))
        }
        try ReproApp.run("/usr/bin/xcrun", ["clang"] + sources + ["-o", path(name)])
        var entitlements: [String] = []
        if disablesLibraryValidation {
            try PropertyListSerialization.data(fromPropertyList: ["com.apple.security.cs.disable-library-validation": true], format: .xml,
                                               options: 0).write(to: folder.appending(path: "lax.entitlements"))
            entitlements = ["--entitlements", path("lax.entitlements")]
        }
        try ReproApp.run("/usr/bin/codesign", ["--force", "--sign", "-"] + options + entitlements + [path(name)])
        return path(name)
    }

    /// The helper at `executable` started on its own, once it listens.
    static func listen(_ executable: String) async throws -> ReproApp.Running {
        let socket = "/tmp/rlp-sealed-\(getpid())-\(UUID().uuidString.prefix(8)).sock"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = [socket]
        try process.run()
        try await RemoteLayerPaneSessionTests.until { access(socket, F_OK) == 0 }
        return ReproApp.Running(socket: socket, process: process)
    }
}

/// The kernel's code-signing operations (`csops`, not in the SDK's headers): op 0 reads a process's status word.
@_silgen_name("csops")
nonisolated private func remoteLayerTestCSOps(_ pid: pid_t, _ ops: UInt32, _ useraddr: UnsafeMutableRawPointer?, _ usersize: Int) -> Int32
