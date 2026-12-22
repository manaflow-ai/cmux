import CmuxNextCompat
import CmuxNextControl
@testable import CmuxNextRemoteLayerPane
import CmuxNextSettings
import CmuxRemoteLayerWire
import CoreGraphics
import Darwin
import Foundation
import ImageIO
import Testing

/// Runs the real doctor on a socket pair. The stand-in answers only messages it actually receives.
@MainActor @Suite(.serialized)
struct RemoteLayerHelperDoctorTests {
    nonisolated final class Helper: RemoteLayerHelperLaunching {
        let fault: String
        let inbox = RemoteLayerFenceInbox(sender: getpid())
        let channel = Mutex<RemoteLayerChannel?>(nil)
        let exit = Mutex<(@Sendable (RemoteLayerHelperExit) -> Void)?>(nil)
        let received = Mutex<[RemoteLayerMessage]>([])
        let killed = Mutex(false)
        let secondSample = Mutex(false)
        let size = Mutex((width: 0, height: 0))
        /// The surface cmux opened, for the "surfaces" stand-in (a version 2 helper, as the SDK is).
        let surface = Mutex<RemoteLayerSurfaceID?>(nil)

        init(_ fault: String) { self.fault = fault }

        func start(_ source: RemoteLayerHelperSource, once: RemoteLayerHelperSigner?) async throws -> RemoteLayerHelperHandle {
            var pair: [Int32] = [-1, -1]
            guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { throw CocoaError(.fileReadUnknown) }
            let peer = RemoteLayerChannel(fd: pair[1], queue: DispatchQueue(label: "doctor.stand-in"),
                                          onMessage: { [weak self] in self?.answer($0) }, onClose: { _ in })
            channel.withLock { $0 = peer }
            return RemoteLayerHelperHandle(fd: pair[0], pid: getpid())
        }

        func watchExit(of pid: pid_t, ended: @escaping @Sendable (RemoteLayerHelperExit) -> Void) {
            exit.withLock { $0 = ended }
        }

        /// What the helper sends about its pane: inside the surface's envelope once cmux opened one.
        private func reply(_ peer: RemoteLayerChannel, _ message: RemoteLayerMessage) {
            if let id = surface.withLock({ $0 }) { peer.send(.surface(id: id, message: message)) } else { peer.send(message) }
        }

        func answer(_ message: RemoteLayerMessage) {
            if case .surface(let id, let inner) = message {
                guard surface.withLock({ $0 }) == id else { return }
                answer(inner)
                return
            }
            received.withLock { $0.append(message) }
            guard let peer = channel.withLock({ $0 }) else { return }
            switch message {
            case .surfaceOpen(let open) where fault == "surfaces":
                surface.withLock { $0 = open.id }
                reply(peer, .context(.init(id: 42)))
            case .hello:
                if fault == "silent" { return }
                if fault == "launchCrash" || fault == "killed" {
                    exit.withLock { $0 }?(.signaled(fault == "killed" ? SIGKILL : SIGSEGV))
                    peer.close()
                    return
                }
                if fault == "closed" { peer.close(); return }
                if fault == "chatter" { peer.send(.ack(.init(seq: 7))); return }
                if fault == "order" { peer.send(.context(.init(id: 9))) }
                // A version 1 helper, unless it is the "surfaces" one: version 2 draws only for an opened surface.
                peer.send(.ready(.init(version: fault == "version" ? 999 : fault == "surfaces" ? remoteLayerProtocolVersion : 1,
                                       pid: fault == "pid" ? 0 : getpid(), name: "Stand-in",
                                       fenceInbox: fault == "noInbox" ? nil : inbox?.name)))
                if fault != "missing", fault != "surfaces" { peer.send(.context(.init(id: fault == "zero" ? 0 : 42))) }
            case .ping(let ping):
                if (fault == "focus" && ping.seq == 2) || (fault == "activation" && ping.seq == 5) { return }
                reply(peer, .ack(.init(seq: fault == "ping" && ping.seq == 1 ? 99 : ping.seq)))
                if fault == "early", ping.seq == 5 { exit.withLock { $0 }?(.exited(0)) }
            case .geometry(let geometry):
                size.withLock { $0 = (Int(geometry.width), Int(geometry.height)) }
                if let number = geometry.fence {
                    let taken = inbox?.take(through: number) ?? []
                    for fence in taken { RemoteLayerFenceInbox.release(fence.port) }
                    guard taken.first?.number == number else { return }
                    if fault == "timeout" { return }
                    if number == 2 {
                        reply(peer, .fenceReleased(.init(fence: fault == "fence" ? 99 : number)))
                        return
                    }
                }
                let width = fault == "resize" && geometry.width == 640 ? 641 : geometry.width
                reply(peer, .resized(.init(width: width, height: geometry.height, fence: geometry.fence)))
            case .snapshot(let request):
                let current = size.withLock { $0 }
                let png = fault == "png" ? "broken" : Self.png(fault == "size" ? 1 : current.width, current.height)
                reply(peer, .picture(.init(id: fault == "id" ? 0 : request.id, png: png, scale: 1)))
            case .quit:
                if fault != "ignore" { exit.withLock { $0 }?(.exited(fault == "crash" ? 1 : 0)) }
            default: break
            }
        }

        static func png(_ width: Int, _ height: Int) -> String {
            let bytes = NSMutableData()
            guard let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                         space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
                  let output = CGImageDestinationCreateWithData(bytes, "public.png" as CFString, 1, nil) else { return "" }
            bitmap.fill(CGRect(x: 0, y: 0, width: width, height: height))
            guard let image = bitmap.makeImage() else { return "" }
            CGImageDestinationAddImage(output, image, nil)
            return CGImageDestinationFinalize(output) ? bytes.base64EncodedString() : ""
        }
    }

    private func doctor(_ helper: Helper, panes: RemoteLayerPanes,
                        appBundle: URL = URL(filePath: "/nonexistent.app")) -> RemoteLayerHelperDoctor {
        var doctor = RemoteLayerHelperDoctor(panes: panes, appBundle: appBundle)
        doctor.launcher = helper
        // Our stand-in reports the test process's own pid. Never signal it.
        doctor.terminate = { ending in
            if !ending.hasEnded { helper.killed.withLock { $0 = true } }
        }
        doctor.handshakeNanos = 300_000_000
        doctor.responseNanos = 300_000_000
        doctor.quitTimeout = .milliseconds(300)
        doctor.exitGrace = .milliseconds(100)
        doctor.idleDuration = .milliseconds(5)
        let sample = doctor.sample
        doctor.sample = { pid in
            guard helper.fault != "sampling", var reading = sample(pid) else { return nil }
            let after = helper.secondSample.withLock { flag in defer { flag = true }; return flag }
            reading.uptimeNanos = after ? 3_000_000_000 : 0
            reading.cpuNanos = after && helper.fault == "cpu" ? 900_000_000 : 0
            reading.physFootprint = helper.fault == "memory" ? 513 * 1_048_576 : 1_048_576
            return reading
        }
        return doctor
    }

    @Test func anAddedHelperByNameSeesTheProtocolInOrder() async throws {
        let panes = RemoteLayerPanes()
        let path = RemoteLayerHelperApprovalTests.signed
        await panes.approvals.add(try RemoteLayerCode.file(path).get().signer, name: "Stand In")
        let helper = Helper("")
        let report = await doctor(helper, panes: panes).run("stand in")
        #expect(report.path == path)
        #expect(report.passed, "\(report.checks)")
        #expect(report.checks.map(\.name) == ["signature", "added", "seal", "stated_access", "launch", "handshake", "ping", "drawing",
                                             "resize_fences", "focus", "activation", "idle_cpu", "idle_memory", "quit"])
        #expect(report.checks.first { $0.name == "stated_access" }?.detail == "CMUXHelperAccess=none")
        #expect(report.json["ok"] as? Bool == true)
        #expect(JSONSerialization.isValidJSONObject(report.json))
        let messages = helper.received.withLock { $0 }
        #expect(messages.first?.type == "hello")
        #expect(messages.last == .quit)
        let widths: [Double] = messages.compactMap {
            if case .geometry(let geometry) = $0 { return geometry.width }
            return nil
        }
        #expect(widths == [320, 640, 1280, 336, 352, 368])
        #expect(messages.filter { $0.type == "snapshot" }.count == 3)
        #expect(messages.filter { $0.type == "focus" || $0.type == "activation" } ==
                [.focus(.init(focused: false)), .focus(.init(focused: true)), .activation(.init(active: false)), .activation(.init(active: true))])
        #expect(!helper.killed.withLock { $0 })
    }

    /// The SDK speaks version 2: it sends a surface's context only after cmux opens the surface, and its replies arrive in
    /// that surface's envelope. The doctor must open one and read inside it, or every SDK helper fails the handshake.
    @Test func aVersionTwoHelperPassesInsideItsSurface() async throws {
        let helper = Helper("surfaces")
        let report = await doctor(helper, panes: RemoteLayerPanes()).run(RemoteLayerHelperApprovalTests.signed)
        let failed = report.checks.filter { !$0.passed && $0.name != "added" && $0.name != "seal" }.map(\.name)
        #expect(failed.isEmpty, "\(report.checks)")
        let messages = helper.received.withLock { $0 }
        #expect(messages.map(\.type).prefix(2) == ["hello", "surface.open"])
        #expect(messages.contains { $0.type == "ping" } && messages.contains { $0.type == "snapshot" })
        #expect(helper.surface.withLock { $0 } == RemoteLayerDoctorProbe.surfaceID)
        #expect(report.checks.first { $0.name == "resize_fences" }?.detail.contains("version 2") == true)
    }

    @Test(arguments: ["silent", "missing", "order", "pid", "version", "zero"])
    func handshakeMustCompleteInOrder(_ fault: String) async {
        let helper = Helper(fault)
        let report = await doctor(helper, panes: RemoteLayerPanes()).run(RemoteLayerHelperApprovalTests.signed)
        expectFailure(report, "handshake")
        #expect(helper.received.withLock { $0.map(\.type) } == ["hello", "quit"])
        #expect(report.checks.last?.passed == true)
    }

    @Test(arguments: [
        ("launchCrash", RemoteLayerHandshakeFailure.ended(.signaled(SIGSEGV))),
        ("killed", .ended(.signaled(SIGKILL))),
        ("closed", .channelClosed(.endOfStream)),
        ("silent", .silent),
        ("chatter", .noReady),
        ("order", .contextBeforeReady),
        ("version", .version(999)),
        ("pid", .pid(0)),
        ("missing", .noContext),
        ("zero", .zeroContext),
    ])
    func handshakeFailuresSayWhatIsWrongAndHowToFixIt(_ fault: String, _ expected: RemoteLayerHandshakeFailure) async throws {
        let helper = Helper(fault)
        let report = await doctor(helper, panes: RemoteLayerPanes()).run(RemoteLayerHelperApprovalTests.signed)
        expectFailure(report, "handshake")
        let row = try #require(report.checks.first { $0.name == "handshake" })
        #expect(row.detail == expected.detail)
        #expect(row.hint == expected.fix)
        if fault == "version" { #expect(row.detail.contains("version 999") && row.detail.contains("version \(remoteLayerProtocolVersion)")) }
        if fault == "killed" { #expect(row.hint?.contains("Team ID") == true) }
        if fault == "closed" { #expect(row.hint?.contains("CMUX_REMOTE_LAYER_FD") == true) }
        if fault == "launchCrash" || fault == "killed" {
            let quit = try #require(report.checks.first { $0.name == "quit" })
            #expect(!quit.passed)
            #expect(quit.detail.contains("ended before cmux sent quit"))
            #expect(!helper.received.withLock { $0.contains(.quit) })
        }
    }

    @Test func theAddedRowNamesATeamIDMismatchARebuildAndAMissingAdd() throws {
        let signer = RemoteLayerHelperSigner(identifier: "dev.example.helper", teamID: "NEWTEAM123", cdhash: "aa", path: "/Applications/Helper.app")
        var old = signer
        old.teamID = "OLDTEAM456"
        let mismatch = RemoteLayerHelperDoctor.addedRow(.changed(RemoteLayerAddedHelper(signer: old, name: "Helper")), signer: signer)
        #expect(!mismatch.passed)
        #expect(mismatch.detail == "Team ID mismatch: added as OLDTEAM456, now signed by NEWTEAM123")
        #expect(mismatch.fix.contains("Sign with Team ID OLDTEAM456") && mismatch.fix.contains("cmux helper add /Applications/Helper.app"))

        var local = signer
        local.teamID = nil
        var rebuilt = local
        rebuilt.cdhash = "bb"
        rebuilt.cdhashes = ["bb"]
        let rebuild = RemoteLayerHelperDoctor.addedRow(.changed(RemoteLayerAddedHelper(signer: local, name: "Helper")), signer: rebuilt)
        #expect(!rebuild.passed)
        #expect(rebuild.detail.contains("rebuilt or replaced"))
        #expect(rebuild.fix == "Run cmux helper add /Applications/Helper.app to trust this build.")

        let missing = RemoteLayerHelperDoctor.addedRow(.notAdded, signer: signer)
        #expect(!missing.passed)
        #expect(missing.fix == "Run cmux helper add /Applications/Helper.app, then rerun doctor.")

        let added = RemoteLayerHelperDoctor.addedRow(.added(RemoteLayerAddedHelper(signer: signer, name: "Helper")), signer: signer)
        #expect(added.passed && added.detail == "added as Helper")
        #expect(RemoteLayerHelperDoctor.signedAs(signer) == "signed as dev.example.helper, Team ID NEWTEAM123")
        #expect(RemoteLayerHelperDoctor.signedAs(local) == "signed as dev.example.helper, ad hoc (no Team ID)")
    }

    @Test func launchFailuresSayHowToFixThem() {
        let signer = RemoteLayerHelperSigner(identifier: "x", teamID: nil, cdhash: "aa", path: "/tmp/x")
        #expect(RemoteLayerHelperDoctor.launchFix(RemoteLayerHelperLauncher.Failure.notAdded(signer), path: "/tmp/x")
                == "Run cmux helper add /tmp/x, then rerun doctor.")
        let notExecutable = RemoteLayerHelperLauncher.Failure.notExecutable("/tmp/x")
        #expect(RemoteLayerHelperDoctor.launchFix(notExecutable, path: "/tmp/x").contains("chmod +x"))
        let refused = RemoteLayerHelperLauncher.Failure.connect("/tmp/s", ECONNREFUSED)
        #expect(RemoteLayerHelperDoctor.launchFix(refused, path: "/tmp/s").contains("listens"))
    }

    @Test func anUnaddedHelperFailsTheAddedRowWithTheAddCommand() async throws {
        let report = await doctor(Helper(""), panes: RemoteLayerPanes()).run(RemoteLayerHelperApprovalTests.signed)
        expectFailure(report, "added")
        let row = try #require(report.checks.first { $0.name == "added" })
        #expect(row.hint == "Run cmux helper add \(RemoteLayerHelperApprovalTests.signed), then rerun doctor.")
    }

    @Test(arguments: ["ping", "resize", "png", "size", "id", "noInbox", "timeout", "fence", "focus", "activation",
                      "sampling", "cpu", "memory", "early", "ignore", "crash"])
    func badRepliesAndResourceUseFailTheirChecks(_ fault: String) async {
        let helper = Helper(fault)
        let report = await doctor(helper, panes: RemoteLayerPanes()).run(RemoteLayerHelperApprovalTests.signed)
        let key = switch fault {
        case "resize", "png", "size", "id": "drawing"
        case "noInbox", "timeout", "fence": "resize_fences"
        case "sampling", "cpu": "idle_cpu"
        case "memory": "idle_memory"
        case "early", "ignore", "crash": "quit"
        default: fault
        }
        expectFailure(report, key)
        #expect(helper.killed.withLock { $0 } == (fault == "ignore"))
        if fault == "sampling" { expectFailure(report, "idle_memory") }
    }

    func expectFailure(_ report: RemoteLayerHelperDoctorReport, _ key: String) {
        #expect(!report.passed)
        #expect(report.json["ok"] as? Bool == false)
        #expect(report.checks.contains { $0.name == key && !$0.passed }, "\(report.checks)")
        #expect(report.checks.filter { !$0.passed }.allSatisfy { $0.hint?.isEmpty == false })
    }

    @Test func unsignedAndUnsealedFilesNeverStart() async throws {
        let helper = Helper("")
        let probe = doctor(helper, panes: RemoteLayerPanes())
        let script = try RemoteLayerHelperApprovalTests.scratch("doctor.sh", Data("#!/bin/sh\nexit 0\n".utf8))
        expectFailure(await probe.run(script), "signature")
        let plain = try RemoteLayerSealedHelperTests.helper("plain", options: [])
        expectFailure(await probe.run(plain), "seal")
        #expect(helper.received.withLock { $0.isEmpty })
    }

    /// The doctor admits a helper the way a pane does, so "Developer ID only" refuses here too.
    @Test func doctorFollowsTheAllowedSourcesPolicy() async throws {
        let panes = RemoteLayerPanes(sourcePolicy: .init(.developerID))
        let probe = RemoteLayerHelperDoctor(panes: panes)
        let launcher = try #require(probe.launcher as? RemoteLayerHelperLauncher)
        #expect(await MainActor.run { launcher.sourcePolicy.current() } == .developerID)
        let report = await probe.run(RemoteLayerHelperApprovalTests.signed)
        expectFailure(report, "launch")
        #expect(report.checks.first { $0.name == "launch" }?.detail.contains("Allowed Sources") == true, "\(report.checks)")
    }

    @Test func admissionIsEnforcedAndDoctorDoesNotGrantAccess() async throws {
        let panes = RemoteLayerPanes()
        let probe = RemoteLayerHelperDoctor(panes: panes)
        let unadded = await probe.run(RemoteLayerHelperApprovalTests.signed)
        expectFailure(unadded, "launch")
        #expect(unadded.checks.first { $0.name == "launch" }?.detail.contains("not a helper you added") == true)
        #expect(panes.helpers.current.isEmpty)
        #expect(await panes.approvals.all().isEmpty)
        let launcher = try #require(probe.launcher as? RemoteLayerHelperLauncher)
        #expect(launcher.running === panes.helpers)
        let path = try Self.bundle(access: "control")
        let code = try RemoteLayerCode.file(path).get()
        await panes.approvals.add(code.signer, name: "Control", access: .control)
        let regular = RemoteLayerHelperLauncher(running: panes.helpers, approvals: panes.approvals)
        #expect(regular.standing(.success(code), launched: true).helper?.access == .control)
        #expect(launcher.standing(.success(code), launched: true).helper == nil)
    }

    @Test(arguments: ["see", "control", "none", "unknown", "non-string"])
    func readsTheSignedDeclaration(_ access: String) async throws {
        let helper = Helper("")
        let path = try Self.bundle(access: access)
        let result = await doctor(helper, panes: RemoteLayerPanes()).run(path)
        let row = try #require(result.checks.first { $0.name == "stated_access" })
        if access == "see" || access == "control" {
            #expect(row.passed)
            #expect(row.detail == "CMUXHelperAccess=\(access)")
        } else {
            expectFailure(result, "stated_access")
            #expect(row.detail == "invalid CMUXHelperAccess")
            #expect(helper.received.withLock { $0.isEmpty })
        }
    }

    private final class NoActions: ControlActionExecutor {
        func performAction(_ request: ControlActionRequest) -> ControlActionOutcome { .ran }
    }

    @Test func controlReturnsAReportForFailedChecksAndRejectsMissingInput() async throws {
        let panes = RemoteLayerPanes()
        let router = ControlRouter(identity: ControlIdentity(version: "test", build: "1", bundleID: nil, tag: nil, processID: 0),
                                   executor: NoActions(), configuration: .init(requestDeadline: .seconds(30)))
        router.register(RemoteLayerControlMethods.make(panes, appBundle: URL(filePath: "/nonexistent.app"), caller: { _ in nil },
                                                       open: { _, _ in
                                                           Issue.record("doctor opened a pane")
                                                           return [:]
                                                       }))
        let method = "remoteLayer.helpers.doctor"
        guard case .failure(let error) = await router.handle(ControlRequest(id: "1", method: method, params: [:])) else {
            Issue.record("accepted missing helper")
            return
        }
        #expect(error.code == "invalid_params")
        let result = try await router.handle(ControlRequest(id: "2", method: method, params: ["helper": "unknown"])).get()
        let report = try #require(result.foundationObject as? [String: Any])
        #expect(report["ok"] as? Bool == false)
        let checks = try #require(report["checks"] as? [[String: Any]])
        #expect(checks.first?["name"] as? String == "signature")
        #expect(checks.first?["hint"] as? String != nil)
    }

    /// A DEV-style app bundle (ad hoc, no hardened runtime) carrying a sample signed as `identifier`, and cmux's own
    /// code as ``RemoteLayerOwnCode/of(_:)`` reads it for an app signed by `team`.
    private static func appWithSample(identifier: String, team: String?) throws -> (app: URL, own: RemoteLayerOwnCode) {
        let app = FileManager.default.temporaryDirectory.appending(path: "DoctorApp-\(UUID().uuidString).app")
        let sample = RemoteLayerPanes.sample(in: app)
        try FileManager.default.createDirectory(at: sample.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(atPath: RemoteLayerHelperApprovalTests.signed, toPath: sample.path)
        try ReproApp.run("/usr/bin/codesign", ["--force", "--sign", "-", "--identifier", identifier, sample.path])
        var signer = try RemoteLayerCode.file(sample.path).get().signer
        signer.identifier = "dev.cmux.test.app"
        signer.teamID = team
        let helpers = RemoteLayerOwnCode.sampleHelpers(at: sample.path, app: signer)
        return (app, RemoteLayerOwnCode(app: [], helpers: helpers, home: RemoteLayerOwnCode.resolved(app.path)))
    }

    @Test func theBundledSampleByItsIdIsCmuxsOwnCode() async throws {
        let (app, own) = try Self.appWithSample(identifier: RemoteLayerOwnCode.sampleIdentifier, team: nil)
        let panes = RemoteLayerPanes(ownCode: own)
        let helper = Helper("")
        let report = await doctor(helper, panes: panes, appBundle: app).run(RemoteLayerPanes.sampleID)
        #expect(report.path == RemoteLayerPanes.sample(in: app).path)
        #expect(report.passed, "\(report.checks)")
        #expect(report.checks.first { $0.name == "added" }?.detail.contains("sample cmux carries") == true)
        #expect(report.checks.first { $0.name == "seal" }?.detail == "cmux's own code, started from this app's bundle")
        #expect(await panes.approvals.all().isEmpty)
    }

    /// The signer pin: a file at the sample's path is the sample only when signed as it, by the app's own team.
    @Test(arguments: [("com.example.impostor", nil), (RemoteLayerOwnCode.sampleIdentifier, "TEAMA12345")] as [(String, String?)])
    func aFileAtTheSamplePathSignedByAnyoneElseIsNotOwnCode(_ identifier: String, _ team: String?) async throws {
        let (app, own) = try Self.appWithSample(identifier: identifier, team: team)
        let helper = Helper("")
        let report = await doctor(helper, panes: RemoteLayerPanes(ownCode: own), appBundle: app).run(RemoteLayerPanes.sampleID)
        expectFailure(report, "added")
        #expect(report.checks.first { $0.name == "added" }?.detail.contains("not signed as cmux-remote-layer-sample") == true)
        expectFailure(report, "seal")
        expectFailure(report, "launch")
        #expect(helper.received.withLock { $0.isEmpty })
    }

    private static func bundle(access: String) throws -> String {
        let folder = FileManager.default.temporaryDirectory.appending(path: "Doctor-\(UUID().uuidString).app")
        let contents = folder.appending(path: "Contents")
        try FileManager.default.createDirectory(at: contents.appending(path: "MacOS"), withIntermediateDirectories: true)
        try FileManager.default.copyItem(atPath: RemoteLayerHelperApprovalTests.signed, toPath: contents.appending(path: "MacOS/Probe").path)
        var info: [String: Any] = ["CFBundleIdentifier": "dev.cmux.test.doctor", "CFBundleExecutable": "Probe",
                                   "CFBundlePackageType": "APPL", "CMUXHelperAccess": access]
        if access == "non-string" { info["CMUXHelperAccess"] = 42 }
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: contents.appending(path: "Info.plist"))
        try ReproApp.run("/usr/bin/codesign", ["--force", "--sign", "-", "--options", "runtime", folder.path])
        return folder.path
    }
}
