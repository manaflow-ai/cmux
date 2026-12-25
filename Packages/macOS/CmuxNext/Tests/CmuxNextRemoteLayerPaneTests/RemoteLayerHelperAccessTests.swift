import CmuxNextCompat
import CmuxNextControl
@testable import CmuxNextRemoteLayerPane
import CmuxRemoteLayerWire
import Darwin
import Foundation
import Testing

/// What a helper may use of cmux itself (PROTOCOL.md, "Using cmux from a helper"): nothing unless its signed
/// Info.plist asks and the person's click on the card gave it; never for code that is not sealed or a build in
/// Preview; lowered at once; and raised by nothing but their click.
@MainActor @Suite(.serialized)
struct RemoteLayerHelperAccessTests {
    typealias Card = RemoteLayerControlMethodsTests.Card

    /// A helper built on this Mac whose embedded Info.plist asks for `access` (nil: no key), signed ad hoc.
    nonisolated static func helper(_ name: String, access: String?, sealed: Bool = true, background: Bool? = nil, host: String = ReproApp.host) throws -> String {
        let folder = FileManager.default.temporaryDirectory.appending(path: "rlp-access-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let path = { (file: String) in folder.appending(path: file).path }
        try Data(host.utf8).write(to: folder.appending(path: "host.c"))
        try Data("int lib_value(void) { return 1; }\n".utf8).write(to: folder.appending(path: "lib.c"))
        var plist: [String: Any] = ["CFBundleIdentifier": "dev.cmux.test.\(name)", "CFBundleName": name]
        if let background { plist[RemoteLayerCode.backgroundKey] = background }
        if let access { plist[RemoteLayerCode.accessKey] = access }
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: folder.appending(path: "Info.plist"))
        try ReproApp.run("/usr/bin/xcrun", ["clang", path("host.c"), path("lib.c"), "-o", path(name),
                                            "-Wl,-sectcreate,__TEXT,__info_plist,\(path("Info.plist"))"])
        try ReproApp.run("/usr/bin/codesign", ["--force", "--sign", "-"] + (sealed ? ["--options", "runtime"] : []) + [path(name)])
        return path(name)
    }

    /// The daemon's side of the handover, recorded: each `(id, level)` it was told.
    nonisolated final class Told: Sendable {
        let levels = Mutex<[String]>([])
        var handover: RemoteLayerCmuxHandover {
            .make(paths: { RemoteLayerCmuxFacts(socket: "/tmp/cmux-test.sock", cli: "/tmp/cmux", env: ["CMUX_TAG": "test"]) },
                  credential: { [self] key, _, access, pid in
                      levels.withLock { $0.append("\(key)=\(access)" + (pid > 0 ? "@pid" : "")) }
                      return access == "none" ? nil : "cmuxlc1.test"
                  })
        }
    }

    @Test func aHelperStatesItsAccessInItsSignedInfoPlist() throws {
        #expect(try RemoteLayerCode.file(Self.helper("control", access: "control")).get().statedAccess == .control)
        #expect(try RemoteLayerCode.file(Self.helper("see", access: "see")).get().statedAccess == .see)
        #expect(try RemoteLayerCode.file(Self.helper("quiet", access: nil)).get().statedAccess == nil)
        // A word cmux does not know asks for nothing.
        #expect(try RemoteLayerCode.file(Self.helper("more", access: "everything")).get().statedAccess == nil)
        #expect(try RemoteLayerCode.file("/bin/sleep").get().statedAccess == nil)
    }

    /// The level in effect is the lower of what the person gave and what the running code asks for, and none for a
    /// helper not added, one added without a level, code that is not sealed, and a new build they have not used.
    @Test func theLevelIsTheLowerOfWhatThePersonGaveAndWhatTheCodeAsksFor() async throws {
        let code = try RemoteLayerCode.file(Self.helper("control", access: "control")).get()
        let approvals = RemoteLayerHelperApprovals(storage: .memory())
        #expect(RemoteLayerHelperStanding.of(code, verdict: approvals.verdict(for: code)).helper == nil)

        // Added before levels existed, or without one: none, though its code asks.
        await approvals.add(code.signer, name: "control")
        var standing = RemoteLayerHelperStanding.of(code, verdict: approvals.verdict(for: code))
        #expect(standing.helper == nil && standing.stated == .control && standing.blocked == nil)

        await approvals.add(code.signer, name: "control", access: .control)
        standing = RemoteLayerHelperStanding.of(code, verdict: approvals.verdict(for: code))
        #expect(standing.helper?.access == .control)
        #expect(standing.helper?.id == "local:\(code.signer.path)")

        // The person gave less than it asks for.
        await approvals.setAccess(code.signer.path, to: .see)
        #expect(RemoteLayerHelperStanding.of(code, verdict: approvals.verdict(for: code)).helper?.access == .see)

        // The code asks for less than the person gave: an entry cannot lift it.
        let modest = try RemoteLayerCode.file(Self.helper("see", access: "see")).get()
        await approvals.add(modest.signer, name: "see", access: .control)
        #expect(RemoteLayerHelperStanding.of(modest, verdict: approvals.verdict(for: modest)).helper?.access == .see)
        let quiet = try RemoteLayerCode.file(Self.helper("quiet", access: nil)).get()
        await approvals.add(quiet.signer, name: "quiet", access: .control)
        #expect(RemoteLayerHelperStanding.of(quiet, verdict: approvals.verdict(for: quiet)).helper == nil)

        // Not sealed: none, and it says why.
        let plain = try RemoteLayerCode.file(Self.helper("plain", access: "control", sealed: false)).get()
        await approvals.add(plain.signer, name: "plain", access: .control)
        standing = RemoteLayerHelperStanding.of(plain, verdict: approvals.verdict(for: plain))
        #expect(standing.helper == nil && standing.blocked == RemoteLayerHelperStanding.notSealedBlock)

        // A new build of it, not yet used: none.
        var earlier = code.signer
        earlier.cdhash = String(repeating: "0", count: 40)
        earlier.cdhashes = [earlier.cdhash]
        await approvals.add(earlier, name: "control", access: .control)
        standing = RemoteLayerHelperStanding.of(code, verdict: approvals.verdict(for: code))
        #expect(standing.helper == nil && standing.blocked == RemoteLayerHelperStanding.previewBlock)
        // Use This Build carries the level over.
        #expect(await approvals.retrust(code.signer)?.access == .control)
        #expect(RemoteLayerHelperStanding.of(code, verdict: approvals.verdict(for: code)).helper?.access == .control)
    }

    /// The card: the same title and buttons, two paragraphs, and one more sentence for a helper that asks to use cmux.
    @Test func theCardSaysWhatTheHelperGetsInTwoParagraphs() throws {
        let signer = try RemoteLayerCode.file("/bin/sleep").get().signer
        func spec(_ access: ControlHelperAccess?, once: Bool = false, widening: Bool = false) -> [String] {
            let request = RemoteLayerApprovalRequest(signer: signer, name: "Notes", changed: false, once: once, requester: .insideCmux("claude"),
                                                     icon: nil, access: access, widening: widening)
            return RemoteLayerApprovalPrompt.words(request)
        }
        let shows = "It will show in a pane and see what you type there."
        let plain = spec(nil)
        #expect(plain.count == 5)
        #expect(plain[0] == "Add “Notes” to cmux?")
        #expect(plain[1].hasSuffix(" " + RemoteLayerStrings.approvalAskedInside("claude")))
        #expect(plain[2] == shows)
        #expect(Array(plain[3...]) == ["Add", "Not Now"])
        // Only the second paragraph differs.
        #expect(spec(.control) == [plain[0], plain[1], shows + " It can also read and type into your terminals and chats, and run commands.",
                                   "Add", "Not Now"])
        #expect(spec(.see)[2] == shows + " It can also see your workspaces, tabs and agent status.")
        // Shown once (code that is not sealed): it says the helper cannot use cmux.
        #expect(spec(.control, once: true)[2].hasSuffix(" It can’t use cmux this time."))
        #expect(!spec(nil, once: true)[2].contains("use cmux"))
        // A helper already added that asks for more.
        #expect(spec(.control, widening: true) == ["Let “Notes” control cmux?", plain[1],
                                                   "It can read and type into your terminals and chats, and run commands.", "Allow", "Not Now"])
    }

    /// The person's one click on Add gives what the card said; code that is not sealed is promised and given nothing.
    @Test func addGivesWhatTheCardSaid() async throws {
        let panes = RemoteLayerPanes(approvals: RemoteLayerHelperApprovals(storage: .memory()))
        let card = Card(panes, answer: .added)
        let control = try RemoteLayerCode.file(Self.helper("control", access: "control")).get().signer
        #expect(await panes.ask(control, changed: false, requester: .cmuxTerminal) == .added)
        #expect(card.shown.last?.access == .control)
        #expect(await panes.check(path: control.path).grantedAccess == .control)
        #expect(await panes.check(path: control.path).json["access"] as? String == "control")

        let plain = try RemoteLayerCode.file(Self.helper("plain", access: "control", sealed: false)).get().signer
        #expect(await panes.ask(plain, changed: false, requester: .cmuxTerminal) == .added)
        #expect(card.shown.last?.access == nil)
        let check = await panes.check(path: plain.path)
        #expect(check.grantedAccess == nil)
        #expect(check.json["access"] as? String == "none" && check.json["access_stated"] as? String == "control")

        let quiet = try RemoteLayerCode.file(Self.helper("quiet", access: nil)).get().signer
        #expect(await panes.ask(quiet, changed: false, requester: .cmuxTerminal) == .added)
        #expect(card.shown.last?.access == nil)
        #expect(await panes.approvals.all().map { $0.access?.rawValue ?? "none" } == ["control", "none", "none"])
    }

    @Test func aDeclinedCardGivesNothing() async throws {
        let panes = RemoteLayerPanes(approvals: RemoteLayerHelperApprovals(storage: .memory()))
        _ = Card(panes, answer: .declined)
        let control = try RemoteLayerCode.file(Self.helper("control", access: "control")).get().signer
        #expect(await panes.ask(control, changed: false, requester: .cmuxTerminal) == .declined)
        #expect(await panes.approvals.all().isEmpty)
    }

    /// `remoteLayer.helpers.access`: lowering asks nothing; raising waits for the person's click on the card, whoever
    /// calls, and never passes what the code asks for.
    @Test func onlyThePersonsClickRaisesALevel() async throws {
        let panes = RemoteLayerPanes(approvals: RemoteLayerHelperApprovals(storage: .memory()))
        let told = Told()
        panes.helpers.handover = told.handover
        let control = try RemoteLayerCode.file(Self.helper("control", access: "control")).get().signer
        await panes.approvals.add(control, name: "control")
        func level() async -> String { await panes.approvals.all().first?.access?.rawValue ?? "none" }

        // Declined: nothing changes (another cmux's card, since a decline is remembered for two minutes). The card
        // names who asked, a helper too.
        let other = RemoteLayerPanes(approvals: panes.approvals)
        let declining = Card(other, answer: .declined)
        var reply = await other.setAccess(control.path, to: .control, requester: .insideCmux("control"))
        #expect(reply["code"] as? String == "declined")
        #expect(declining.shown.map(\.widening) == [true] && declining.shown.first?.access == .control)
        #expect(declining.shown.first?.requester == .insideCmux("control"))
        #expect(await level() == "none")

        // Their click raises it.
        var card = Card(panes, answer: .added)
        reply = await panes.setAccess("control", to: .see, requester: .cmuxTerminal)
        #expect(reply["changed"] as? Bool == true && card.shown.count == 1)
        #expect(await level() == "see")
        reply = await panes.setAccess("control", to: .control, requester: .cmuxTerminal)
        #expect(card.shown.count == 2)
        #expect(await level() == "control")

        // Reading and lowering ask nothing; the daemon is told a level is gone.
        card = Card(panes, answer: nil)
        reply = await panes.setAccess("control", to: nil, read: true, requester: .cmuxTerminal)
        #expect((reply["helper"] as? [String: Any])?["access"] as? String == "control")
        reply = await panes.setAccess("control", to: .see, requester: .cmuxTerminal)
        #expect(await level() == "see")
        reply = await panes.setAccess("control", to: nil, requester: .cmuxTerminal)
        #expect(await level() == "none")
        #expect(card.shown.isEmpty)
        #expect(told.levels.withLock { $0.last } == "\(RemoteLayerHelperStanding.daemonKey("local:\(control.path)"))=none")

        // Never past what the code asks for, nor for code that is not sealed, and no card is shown for either.
        let modest = try RemoteLayerCode.file(Self.helper("see", access: "see")).get().signer
        await panes.approvals.add(modest, name: "see")
        #expect(await panes.setAccess(modest.path, to: .control, requester: .cmuxTerminal)["code"] as? String == "not_stated")
        let plain = try RemoteLayerCode.file(Self.helper("plain", access: "control", sealed: false)).get().signer
        await panes.approvals.add(plain, name: "plain")
        #expect(await panes.setAccess(plain.path, to: .control, requester: .cmuxTerminal)["code"] as? String == "not_sealed")
        #expect(await panes.setAccess("nobody", to: .see, requester: .cmuxTerminal)["code"] as? String == "not_found")
        #expect(card.shown.isEmpty)
    }

    /// A started helper: the socket knows its pid at its level before it runs, it starts with where cmux is, and a
    /// level taken away is gone from its next request.
    @Test func aStartedHelperHasItsLevelUntilItIsTakenAway() async throws {
        guard try RemoteLayerSealedHelperTests.thisMacSealsProcesses() else { return }
        let path = try Self.helper("control", access: "control")
        let signer = try RemoteLayerCode.file(path).get().signer
        let approvals = RemoteLayerHelperApprovals(storage: .memory())
        await approvals.add(signer, name: "control", access: .control)
        let running = RemoteLayerHelperPIDs()
        let told = Told()
        running.handover = told.handover
        let changed = Mutex<[pid_t]>([])
        running.admission.onChange { pid in changed.withLock { $0.append(pid) } }
        let launcher = RemoteLayerHelperLauncher(running: running, approvals: approvals)
        let socket = "/tmp/rlp-access-\(getpid())-\(UUID().uuidString.prefix(8)).sock"
        defer { unlink(socket) }
        let handle = try await launcher.start(.launch(path: path, arguments: [socket]))
        defer { RemoteLayerSealedHelperTests.end(handle) }
        let id = "local:\(signer.path)"
        #expect(running.grant(of: handle.pid) == ControlHelperPeer(id: id, name: "control", access: .control))
        #expect(handle.standing.helper?.access == .control)
        #expect(handle.facts?.env["CMUX_SOCKET_PATH"] == "/tmp/cmux-test.sock")
        #expect(handle.facts?.env["CMUX_HELPER_ID"] == id)
        #expect(handle.facts?.env["CMUX_LAUNCH_CREDENTIAL"] == "cmuxlc1.test")
        #expect(handle.facts?.startEnvironment["CMUX_HELPER_CLI"] == "/tmp/cmux")
        // Told before the start, for the credential the helper starts with, and again with its process, still stopped.
        let key = RemoteLayerHelperStanding.daemonKey(id)
        #expect(told.levels.withLock { $0 } == ["\(key)=control", "\(key)=control@pid"])

        // Lowered: the socket holds the running helper to it from this call on, and its streams are told to end.
        await approvals.setAccess(id, to: .see)
        var (standing, facts) = await launcher.standing(of: handle.pid)
        #expect(standing.helper?.access == .see && facts != nil)
        #expect(running.grant(of: handle.pid)?.access == .see)
        // Taken away.
        await approvals.setAccess(id, to: nil)
        (standing, facts) = await launcher.standing(of: handle.pid)
        #expect(standing.helper == nil && facts == nil)
        #expect(running.grant(of: handle.pid) == nil)
        #expect(changed.withLock { $0 } == [handle.pid, handle.pid, handle.pid])
        #expect(told.levels.withLock { $0.last } == "\(key)=none@pid")
        // Removed from the list: still none.
        _ = await approvals.remove(id)
        #expect(await launcher.standing(of: handle.pid).0.helper == nil)
        // A pid that is no running helper's has no standing, whatever the list says.
        #expect(await launcher.standing(of: getpid()).0.helper == nil)
    }

    /// A new build starts in Preview with nothing of cmux; the person's Use This Build gives it the helper's level.
    @Test func aBuildInPreviewHasNoAccessUntilThePersonUsesIt() async throws {
        guard try RemoteLayerSealedHelperTests.thisMacSealsProcesses() else { return }
        let path = try Self.helper("control", access: "control")
        let signer = try RemoteLayerCode.file(path).get().signer
        var earlier = signer
        earlier.cdhash = String(repeating: "0", count: 40)
        earlier.cdhashes = [earlier.cdhash]
        let approvals = RemoteLayerHelperApprovals(storage: .memory())
        await approvals.add(earlier, name: "control", access: .control)
        let running = RemoteLayerHelperPIDs()
        let told = Told()
        running.handover = told.handover
        let launcher = RemoteLayerHelperLauncher(running: running, approvals: approvals)
        let socket = "/tmp/rlp-access-\(getpid())-\(UUID().uuidString.prefix(8)).sock"
        defer { unlink(socket) }
        let handle = try await launcher.start(.launch(path: path, arguments: [socket]))
        defer { RemoteLayerSealedHelperTests.end(handle) }
        #expect(handle.preview != nil)
        #expect(running.grant(of: handle.pid) == nil)
        #expect(handle.standing.blocked == RemoteLayerHelperStanding.previewBlock && handle.facts == nil)
        #expect(told.levels.withLock { $0.allSatisfy { $0.contains("=none") } })

        #expect(await approvals.retrust(signer) != nil)
        let (standing, facts) = await launcher.standing(of: handle.pid)
        #expect(standing.helper?.access == .control && standing.blocked == nil)
        #expect(facts?.env["CMUX_LAUNCH_CREDENTIAL"] == "cmuxlc1.test")
        #expect(running.grant(of: handle.pid)?.access == .control)
    }

    /// A helper the person never gave a level, and one cmux did not start, are in the socket's eyes helpers with none.
    @Test func aHelperWithoutALevelStartsWithNothingOfCmux() async throws {
        guard try RemoteLayerSealedHelperTests.thisMacSealsProcesses() else { return }
        let path = try Self.helper("control", access: "control")
        let approvals = RemoteLayerHelperApprovals(storage: .memory())
        await approvals.add(try RemoteLayerCode.file(path).get().signer, name: "control")
        let running = RemoteLayerHelperPIDs()
        let told = Told()
        running.handover = told.handover
        let launcher = RemoteLayerHelperLauncher(running: running, approvals: approvals)
        let socket = "/tmp/rlp-access-\(getpid())-\(UUID().uuidString.prefix(8)).sock"
        defer { unlink(socket) }
        let handle = try await launcher.start(.launch(path: path, arguments: [socket]))
        defer { RemoteLayerSealedHelperTests.end(handle) }
        #expect(running.current == [handle.pid])
        #expect(running.grant(of: handle.pid) == nil)
        #expect(handle.facts == nil && handle.standing.stated == .control)
        #expect(told.levels.withLock { $0.allSatisfy { $0.contains("=none") } })
    }

    /// A helper's own `accessRequest` only asks: without the person's click on the card nothing changes, and with it
    /// the running helper has the level from then on. A helper cannot be raised past what its code asks for.
    @Test func aHelpersOwnRequestTakesThePersonsClick() async throws {
        guard try RemoteLayerSealedHelperTests.thisMacSealsProcesses() else { return }
        let path = try Self.helper("control", access: "control")
        let signer = try RemoteLayerCode.file(path).get().signer
        let socket = "/tmp/rlp-access-\(getpid())-\(UUID().uuidString.prefix(8)).sock"
        defer { unlink(socket) }
        func level(_ panes: RemoteLayerPanes) async -> String { await panes.approvals.all().first?.access?.rawValue ?? "none" }
        func started(_ panes: RemoteLayerPanes) async throws -> RemoteLayerPaneSession {
            await panes.approvals.add(signer, name: "control")
            panes.prepare("tab", source: .launch(path: path, arguments: [socket]))
            let session = panes.session(for: "tab")
            try await RemoteLayerPaneSessionTests.until { session.pid > 0 }
            #expect(panes.helpers.grant(of: session.pid) == nil)
            return session
        }

        // Declined: it stays without.
        let declining = RemoteLayerPanes(approvals: RemoteLayerHelperApprovals(storage: .memory()))
        var card = Card(declining, answer: .declined)
        var session = try await started(declining)
        declining.accessRequested(.init(id: 1, access: .control), session: session)
        try await RemoteLayerPaneSessionTests.until { card.shown.count == 1 }
        #expect(card.shown.first?.widening == true && card.shown.first?.requester == .insideCmux("control"))
        try await declining.settle()
        #expect(await level(declining) == "none")
        #expect(declining.helpers.grant(of: session.pid) == nil)
        session.forceQuit()
        declining.close("tab")

        // Their click: the running helper has it.
        let panes = RemoteLayerPanes(approvals: RemoteLayerHelperApprovals(storage: .memory()))
        card = Card(panes, answer: .added)
        session = try await started(panes)
        panes.accessRequested(.init(id: 2, access: .see), session: session)
        try await RemoteLayerPaneSessionTests.until { panes.helpers.grant(of: session.pid)?.access == .see }
        #expect(await level(panes) == "see")
        try await RemoteLayerPaneSessionTests.until { session.access.standing.helper?.access == .see }
        // Asking for what it has, or less, asks the person nothing and lowers nothing.
        panes.accessRequested(.init(id: 3, access: .see), session: session)
        panes.accessRequested(.init(id: 4, access: .none), session: session)
        try await panes.settle()
        #expect(card.shown.count == 1)
        #expect(await level(panes) == "see")
        session.forceQuit()
        panes.close("tab")
    }

    /// What the pane tells its helper (`hello.cmux`, `access`) and reports (`remoteLayer.state`).
    @Test func thePaneTellsItsHelperItsLevelAndWhereCmuxIs() {
        let access = RemoteLayerPaneAccess()
        #expect(access.hello.access == .none && access.hello.socket == nil)
        #expect(access.report["access"] as? String == "none")
        let facts = RemoteLayerCmuxFacts(socket: "/tmp/s", cli: "/tmp/cmux", env: ["CMUX_SOCKET_PATH": "/tmp/s"])
        access.set(.init(helper: ControlHelperPeer(id: "local:/a", name: "a", access: .control), stated: .control, id: "local:/a", name: "a"),
                   facts: facts)
        #expect(access.hello.access == .control && access.hello.socket == "/tmp/s" && access.hello.cli == "/tmp/cmux")
        #expect(access.message.env == ["CMUX_SOCKET_PATH": "/tmp/s"])
        #expect(access.report["access"] as? String == "control" && access.report["access_stated"] as? String == "control")
        // Without a level it is told why, and never where cmux is.
        access.set(.init(stated: .control, blocked: RemoteLayerHelperStanding.previewBlock, id: "local:/a", name: "a"), facts: facts)
        #expect(access.hello.access == .none && access.hello.blocked == "preview")
        #expect(access.hello.socket == nil && access.hello.env == nil)
        #expect(access.report["access_blocked"] as? String == "preview")
        access.ended()
        #expect(access.report["access_stated"] as? String == "none")
    }

    /// The daemon knows a helper by a key made of letters and digits, the same each time and different per helper.
    @Test func theDaemonKeyIsStablePerHelper() {
        let key = RemoteLayerHelperStanding.daemonKey("local:/Users/me/Notes.app")
        #expect(key == RemoteLayerHelperStanding.daemonKey("local:/Users/me/Notes.app"))
        #expect(key != RemoteLayerHelperStanding.daemonKey("local:/Users/me/Other.app"))
        #expect(key.count == 33 && key.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) })
    }
}

extension RemoteLayerPanes {
    /// Lets the tasks a request started run to their end (each hops to the approvals' queue and back).
    func settle() async throws {
        for _ in 0..<20 {
            _ = await approvals.all()
            try await Task.sleep(for: .milliseconds(10)) // test: lets queued hops finish, a fixed number of rounds
        }
    }
}
