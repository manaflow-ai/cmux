@testable import CmuxNextRemoteLayerPane
import Darwin
import Foundation
import Testing

/// Only helpers the person added are shown (PROTOCOL.md, "Which helpers cmux shows"): identity is the code signature,
/// read from the file and again from the running process.
@Suite(.serialized)
nonisolated struct RemoteLayerHelperApprovalTests {
    /// A signed program every Mac has (ad hoc to this check: no team).
    static let signed = "/bin/sleep"

    static func scratch(_ name: String, _ contents: Data, executable: Bool = true) throws -> String {
        let folder = FileManager.default.temporaryDirectory.appending(path: "rlp-approvals-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: name)
        try contents.write(to: file)
        if executable { chmod(file.path, 0o755) }
        return file.path
    }

    static func code(_ path: String) throws -> RemoteLayerCode {
        try RemoteLayerCode.file(path).get()
    }

    @Test func aSignedProgramReadsItsIdentifierAndBuild() throws {
        let code = try Self.code(Self.signed)
        #expect(!code.signer.identifier.isEmpty)
        #expect(code.signer.cdhash.count == 40)
        #expect(code.signer.path == Self.signed)
        #expect(code.satisfies("identifier \"\(code.signer.identifier)\" and cdhash H\"\(code.signer.cdhash)\""))
        #expect(!code.satisfies("identifier \"not.\(code.signer.identifier)\""))
    }

    /// A universal file holds a build per architecture, and the kernel picks the one that runs (on Apple silicon not
    /// the one a read of the file starts with): cmux reads each, so the person's yes covers the one that runs.
    @Test func aUniversalFileReadsTheBuildOfEachArchitecture() throws {
        let file = try Self.code(Self.signed).signer
        let slices = RemoteLayerCode.slices(of: URL(fileURLWithPath: Self.signed))
        #expect(slices.count > 1, "\(Self.signed) ships universal")
        #expect(file.cdhashes.count == slices.count)
        #expect(Set(file.cdhashes).count == file.cdhashes.count)
        #expect(file.cdhashes.contains(file.cdhash))
        let entry = RemoteLayerAddedHelper(signer: file, name: "sleep")
        #expect(entry.builds == file.cdhashes)
        #expect(entry.requirement.components(separatedBy: " or ").count == slices.count)
        // A thin file, or no Mach-O at all, holds one build: the one read.
        let script = try Self.scratch("helper.sh", Data("#!/bin/sh\n".utf8))
        #expect(RemoteLayerCode.slices(of: URL(fileURLWithPath: script)).isEmpty)
    }

    /// A helper read from its running process (attached by its socket, or a rebuild in Preview) runs one build of its
    /// universal file. The person's Add or Use This Build of it covers each build of the file, so cmux starting that
    /// file later shows it, not Preview (an attached helper once held only the build that ran).
    @Test func addingARunningHelperCoversEachBuildOfItsFile() async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Self.signed)
        process.arguments = ["30"]
        try process.run()
        defer {
            process.terminate()
            process.waitUntilExit()
        }
        let running = try RemoteLayerCode.process(process.processIdentifier).get()
        #expect(running.signer.cdhashes == [running.signer.cdhash])  // the kernel's one build
        let file = try Self.code(Self.signed)
        #expect(file.signer.cdhashes.contains(running.signer.cdhash))
        let approvals = RemoteLayerHelperApprovals(storage: .memory())
        var asked: RemoteLayerHelperSigner?
        do {
            _ = try RemoteLayerHelperLauncher.admit(.success(running), approvals: approvals)
        } catch let failure as RemoteLayerHelperLauncher.Failure {
            if case .notAdded(let signer) = failure { asked = signer }
        }
        let signer = try #require(asked)  // what the card's Add records
        #expect(Set(signer.cdhashes) == Set(file.signer.cdhashes))
        let entry = await approvals.add(signer, name: "sleep")
        #expect(approvals.verdict(for: file) == .added(entry))  // cmux starting the file: shown, not Preview
        #expect(approvals.verdict(for: running) == .added(entry))
        // Code already read whole, or a thin file's, is left as read.
        #expect(file.withFileBuilds().signer == file.signer)
    }

    @Test func aScriptOrUnsignedFileIsNeverAHelper() throws {
        let script = try Self.scratch("helper.sh", Data("#!/bin/sh\nexit 0\n".utf8))
        #expect(throws: RemoteLayerSignatureProblem.script(script)) { try RemoteLayerCode.file(script).get() }
        let unsigned = try Self.scratch("helper", Data((0..<256).map { UInt8($0) }))
        #expect(throws: (any Error).self) { try RemoteLayerCode.file(unsigned).get() }
    }

    @Test func aHelperIsShownOnlyOnceAdded_andTheListOutlivesTheProcess() async throws {
        let storage = RemoteLayerHelperApprovals.Storage.memory()
        let approvals = RemoteLayerHelperApprovals(storage: storage)
        let code = try Self.code(Self.signed)
        #expect(approvals.verdict(for: code) == .notAdded)
        let entry = await approvals.add(code.signer, name: "sleep")
        #expect(approvals.verdict(for: code) == .added(entry))
        // Read again from where it is kept, as the next launch of cmux does (the save runs off the caller's thread).
        approvals.waitForSaves()
        #expect(RemoteLayerHelperApprovals(storage: storage).verdict(for: code) == .added(entry))
        #expect(await approvals.remove("sleep") == entry)
        #expect(approvals.verdict(for: code) == .notAdded)
    }

    /// A helper built on this Mac is trusted for one build: other code at its path is "changed" until the person
    /// allows it, or a program in a cmux terminal reloads it.
    @Test func otherCodeAtAnAddedPathIsChangedUntilAllowedOrReloaded() async throws {
        let approvals = RemoteLayerHelperApprovals(storage: .memory())
        let code = try Self.code(Self.signed)
        var earlier = code.signer
        earlier.cdhash = String(repeating: "0", count: 40)
        earlier.cdhashes = [earlier.cdhash]
        let entry = await approvals.add(earlier, name: "sleep")
        #expect(approvals.verdict(for: code) == .changed(entry))
        let moved = try #require(await approvals.retrust(code.signer))
        #expect(moved.cdhash == code.signer.cdhash)
        #expect(moved.builds == code.signer.cdhashes)
        #expect(approvals.verdict(for: code) == .added(moved))
        // Another program's code is no rebuild of it.
        var other = code.signer
        other.identifier = "com.example.other"
        #expect(await approvals.retrust(other) == nil)
    }

    /// A rebuilt helper is the same helper through a symbolic link: its file was added as `/tmp/...`, and its running
    /// process is at `/private/tmp/...` (a new build under `/tmp` was refused as not added, never shown in Preview).
    @Test func aRebuildReachedThroughASymbolicLinkIsTheSameHelper() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "rlp-link-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data().write(to: folder.appending(path: "app"))
        let link = folder.appending(path: "link").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: folder.path)
        let approvals = RemoteLayerHelperApprovals(storage: .memory())
        let added = RemoteLayerHelperSigner(identifier: "dev.cmux.test.link", teamID: nil, cdhash: "aa", path: link + "/app")
        let entry = await approvals.add(added, name: "link")
        var rebuilt = added
        (rebuilt.cdhash, rebuilt.cdhashes, rebuilt.path) = ("bb", ["bb"], RemoteLayerOwnCode.resolved(folder.path) + "/app")
        #expect(rebuilt.path != added.path)
        #expect(entry.isSameHelper(rebuilt))
        #expect(await approvals.retrust(rebuilt)?.cdhash == "bb")
        // Another file is another helper.
        rebuilt.path = folder.path + "/other"
        #expect(!entry.isSameHelper(rebuilt))
    }

    /// A developer's helper (a team from Apple) stays added across its updates: the requirement is the team and the
    /// identifier, not one build.
    @Test func aDevelopersHelperIsKeyedOnTeamAndIdentifier() {
        let signer = RemoteLayerHelperSigner(identifier: "com.example.viewer", teamID: "ABCDE12345", cdhash: "aa", path: "/Applications/Viewer.app")
        let entry = RemoteLayerAddedHelper(signer: signer, name: "Viewer")
        #expect(entry.id == "ABCDE12345.com.example.viewer")
        #expect(entry.cdhash == nil)
        #expect(entry.requirement == "anchor apple generic and identifier \"com.example.viewer\" and certificate leaf[subject.OU] = \"ABCDE12345\"")
        var update = signer
        update.cdhash = "bb"
        #expect(entry.covers(update))
        var impostor = signer
        impostor.teamID = nil
        #expect(!entry.covers(impostor))
    }

    @Test func identifiersThatCouldEndAQuotedRequirementAreRefused() {
        #expect(RemoteLayerCode.isPlain("com.example.viewer-2_b"))
        #expect(!RemoteLayerCode.isPlain("x\" or anchor apple"))
        #expect(!RemoteLayerCode.isPlain(""))
        #expect(RemoteLayerCode.isTeam("ABCDE12345"))
        #expect(!RemoteLayerCode.isTeam("abc\""))
    }

    /// The launcher starts no code the person has not added, and the running process is checked too.
    @Test func theLauncherStartsOnlyAddedHelpers() async throws {
        let approvals = RemoteLayerHelperApprovals(storage: .memory())
        let launcher = RemoteLayerHelperLauncher(running: RemoteLayerHelperPIDs(), approvals: approvals)
        await #expect(throws: RemoteLayerHelperLauncher.Failure.self) {
            _ = try await launcher.start(.launch(path: Self.signed, arguments: ["30"]))
        }
        let entry = try await approvals.add(Self.code(Self.signed).signer, name: "sleep")
        // Apple's code is sealed, except on a Mac with System Integrity Protection off, where no process is and the
        // start takes the person's word (RemoteLayerSealedHelperTests).
        let once = try RemoteLayerSealedHelperTests.thisMacSealsProcesses() ? nil : Self.code(Self.signed).signer
        let handle = try await launcher.start(.launch(path: Self.signed, arguments: ["30"]), once: once)
        defer {
            Darwin.close(handle.fd)
            Darwin.kill(handle.pid, SIGKILL)
            var status: Int32 = 0
            while waitpid(handle.pid, &status, 0) < 0, errno == EINTR {}
        }
        // The process runs one of the file's builds, which the person added: as added, not in Preview.
        let running = try RemoteLayerCode.process(handle.pid).get()
        #expect(try Self.code(Self.signed).signer.cdhashes.contains(running.signer.cdhash))
        #expect(approvals.verdict(for: running) == .added(entry))
        #expect(handle.preview == nil)
    }

    @Test func cmuxsOwnHelperNeedsNoAdding() async throws {
        let launcher = RemoteLayerHelperLauncher(running: RemoteLayerHelperPIDs(), approvals: RemoteLayerHelperApprovals(storage: .memory()),
                                                 ownCode: RemoteLayerOwnCode(helpers: [try Self.code(Self.signed).signer]))
        let handle = try await launcher.start(.launch(path: Self.signed, arguments: ["30"]))
        Darwin.close(handle.fd)
        Darwin.kill(handle.pid, SIGKILL)
        var status: Int32 = 0
        while waitpid(handle.pid, &status, 0) < 0, errno == EINTR {}
        #expect(handle.preview == nil)
    }

    /// cmux's own helper is its signature, never its path: a file swapped in at the sample's path after cmux read the
    /// sample's signer is code like any other, refused until the person adds it. It was once own code by its path.
    @Test func aSwappedOwnHelperIsRefused() async throws {
        let path = try Self.scratch("helper", Data(contentsOf: URL(fileURLWithPath: "/usr/bin/true")))
        let launcher = RemoteLayerHelperLauncher(running: RemoteLayerHelperPIDs(), approvals: RemoteLayerHelperApprovals(storage: .memory()),
                                                 ownCode: RemoteLayerOwnCode(helpers: [try Self.code(path).signer]))
        // A new file, not new bytes in the old one: what a person's or a program's copy over it does.
        try FileManager.default.removeItem(atPath: path)
        try Data(contentsOf: URL(fileURLWithPath: "/bin/echo")).write(to: URL(fileURLWithPath: path))
        chmod(path, 0o755)
        await #expect(throws: RemoteLayerHelperLauncher.Failure.self) {
            _ = try await launcher.start(.launch(path: path, arguments: []))
        }
    }

    /// The running process is checked by its signature too, cmux's own helper as any other: a process of other code
    /// (a file swapped between the launch's two reads) is refused. The check of the process was once skipped for a
    /// path that was cmux's own.
    @Test func aRunningProcessOfOtherCodeIsNotOwnCode() throws {
        let sleep = Process()
        sleep.executableURL = URL(fileURLWithPath: Self.signed)
        sleep.arguments = ["30"]
        try sleep.run()
        defer {
            sleep.terminate()
            sleep.waitUntilExit()
        }
        let running = RemoteLayerCode.process(sleep.processIdentifier)
        let approvals = RemoteLayerHelperApprovals(storage: .memory())
        let notOwn = RemoteLayerHelperLauncher(running: RemoteLayerHelperPIDs(), approvals: approvals,
                                               ownCode: RemoteLayerOwnCode(helpers: [try Self.code("/usr/bin/true").signer]))
        #expect(throws: RemoteLayerHelperLauncher.Failure.self) { _ = try notOwn.admit(running) }
        let own = RemoteLayerHelperLauncher(running: RemoteLayerHelperPIDs(), approvals: approvals,
                                            ownCode: RemoteLayerOwnCode(helpers: [try Self.code(Self.signed).signer]))
        #expect(try own.admit(running) == nil)
    }

    @Test func aRefusalIsABlockThePaneShows() throws {
        let signer = try Self.code(Self.signed).signer
        #expect(RemoteLayerHelperBlock(RemoteLayerHelperLauncher.Failure.notAdded(signer)) == .notAdded(signer))
        #expect(RemoteLayerHelperBlock(RemoteLayerHelperLauncher.Failure.notSigned(.unsigned("/x")))?.code == "not_signed")
        #expect(RemoteLayerHelperBlock(RemoteLayerHelperLauncher.Failure.spawn(1)) == nil)
    }
}
