import CmuxNextWakeups
import CmuxRemoteLayerWire
import Darwin
import Foundation

nonisolated struct RemoteLayerHelperDoctorReport: Sendable {
    struct Check: Sendable {
        let name: String
        let passed: Bool
        let detail: String
        let hint: String?
    }

    let path: String
    private(set) var checks: [Check] = []
    init(path: String) { self.path = path }

    var passed: Bool { !checks.isEmpty && checks.allSatisfy(\.passed) }

    var json: [String: Any] {
        let rows: [[String: Any]] = checks.map {
            ["name": $0.name, "passed": $0.passed, "detail": $0.detail, "hint": $0.hint ?? NSNull()]
        }
        return ["path": path, "ok": passed, "checks": rows]
    }

    mutating func record(_ name: String, _ passed: Bool, _ detail: String, fix: String) {
        checks.append(Check(name: name, passed: passed, detail: detail, hint: passed ? nil : fix))
    }

    /// Keep a stable list of rows for scripts, including checks blocked by an earlier failure.
    mutating func blocked(by reason: String, from first: String, throughQuit: Bool = true) {
        let order = ["added", "seal", "stated_access", "launch", "handshake", "ping", "drawing", "resize_fences",
                     "focus", "activation", "idle_cpu", "idle_memory", "quit"]
        for key in order.drop(while: { $0 != first }) where throughQuit || key != "quit" {
            let hint = reason == "process sampling" ? "Keep the helper running throughout the three-second idle sample." :
                "Fix \(reason) first and rerun doctor."
            record(key, false, "skipped after \(reason) failed", fix: hint)
        }
    }
}

/// Runs the pane protocol off the UI thread, without opening a tab, asking for approval or sending user input.
nonisolated struct RemoteLayerHelperDoctor: Sendable {
    let approvals: RemoteLayerHelperApprovals
    /// cmux's own code (this app and the sample it carries), which needs no adding.
    let ownCode: RemoteLayerOwnCode
    /// The app bundle whose sample ``RemoteLayerPanes/sampleID`` names.
    let appBundle: URL
    var launcher: any RemoteLayerHelperLaunching
    var terminate: @Sendable (RemoteLayerHelperEnding) -> Void = { $0.killUnlessEnded() }
    var sample: @Sendable (pid_t) -> ProcessUsage? = { ProcessUsage.sample($0) }
    var handshakeNanos: UInt64 = 10_000_000_000
    var responseNanos: UInt64 = 1_000_000_000
    var fenceNanos: UInt64 = 100_000_000
    var idleDuration: Duration = .seconds(3)
    var quitTimeout: Duration = .seconds(2)
    /// How long a helper that went quiet gets to report an exit, so a crash reads as a crash and not a silence.
    var exitGrace: Duration = .milliseconds(250)

    init(panes: RemoteLayerPanes, appBundle: URL = Bundle.main.bundleURL) {
        approvals = panes.approvals
        ownCode = panes.ownCode
        self.appBundle = appBundle
        var launcher = RemoteLayerHelperLauncher(running: panes.helpers, approvals: panes.approvals, ownCode: panes.ownCode,
                                                 sourcePolicy: panes.sourcePolicy)
        launcher.diagnosing = true
        self.launcher = launcher
    }

    @concurrent
    func run(_ query: String) async -> RemoteLayerHelperDoctorReport {
        let sample = RemoteLayerPanes.sample(in: appBundle).path
        let path = query == RemoteLayerPanes.sampleID ? sample
            : RemoteLayerHelperApprovals.find(query, in: await approvals.all())?.path ?? (query as NSString).expandingTildeInPath
        var report = RemoteLayerHelperDoctorReport(path: path)
        guard path.hasPrefix("/"), !path.utf8.contains(0) else {
            report.record("signature", false, "unknown helper name or invalid path",
                          fix: "Use a name from cmux helper list or pass an absolute path.")
            report.blocked(by: "signature", from: "added")
            return report
        }
        switch RemoteLayerCode.file(path) {
        case .failure(let problem):
            report.record("signature", false, problem.description, fix: "Check the path and sign the app or executable with codesign.")
            report.blocked(by: "signature", from: "added")
            return report
        case .success(let code):
            report.record("signature", true, Self.signedAs(code.signer), fix: "")
            // The sample is cmux's own only when signed as the sample by this app's team and started from this app's
            // bundle (``RemoteLayerOwnCode``); any other file, at its path or not, is checked against the person's list.
            let own = ownCode.owns(code, launched: true)
            let atSample = RemoteLayerOwnCode.resolved(path) == RemoteLayerOwnCode.resolved(sample)
            let added = own ? Self.ownRow(sample: atSample)
                : atSample ? Self.foreignSampleRow(code.signer) : Self.addedRow(approvals.verdict(for: code), signer: code.signer)
            report.record("added", added.passed, added.detail, fix: added.fix)
            // Own code without the hardened runtime (a DEV build's sample) runs only as cmux starts it from its bundle.
            let hardened = code.sealed && code.filesAreIntact()
            let sealed = hardened || own
            report.record("seal", sealed, hardened ? "hardened and intact" : own ? "cmux's own code, started from this app's bundle"
                : "unsealed or modified code",
                          fix: "Sign with the hardened runtime and library validation, then verify nested code.")
            let access = code.statedAccess?.rawValue ?? "none"
            report.record("stated_access", !code.invalidAccessDeclaration,
                          code.invalidAccessDeclaration ? "invalid CMUXHelperAccess" : "CMUXHelperAccess=\(access)",
                          fix: "Set CMUXHelperAccess to see or control in the signed Info.plist, or omit it for none.")
            guard sealed, !code.invalidAccessDeclaration else {
                report.blocked(by: sealed ? "stated_access" : "seal", from: "launch")
                return report
            }
        }

        let handle: RemoteLayerHelperHandle
        do {
            try Task.checkCancellation()
            handle = try await launcher.start(.launch(path: path, arguments: []))
        } catch {
            report.record("launch", false, "\(error)", fix: Self.launchFix(error, path: path))
            report.blocked(by: "launch", from: "handshake")
            return report
        }
        let probe = RemoteLayerDoctorProbe(handle: handle, launcher: launcher)
        defer { probe.close(terminate: terminate) }
        report.record("launch", true, "started pid \(handle.pid) with no cmux access", fix: "")
        switch await probe.handshake(nanos: handshakeNanos, grace: exitGrace) {
        case .success(let ready):
            report.record("handshake", true, "hello → ready → context", fix: "")
            await exercise(probe, ready: ready, report: &report)
        case .failure(let failure):
            report.record("handshake", false, failure.detail, fix: failure.fix)
            report.blocked(by: "handshake", from: "ping", throughQuit: false)
        }
        let earlyExit = probe.hasExited ? await probe.waitForExit(timeout: .zero) : nil
        let exit = await probe.quit(timeout: quitTimeout)
        var quitDetail = "no exit within 2 s of quit"
        if let exit {
            quitDetail = exit.description
        } else if let earlyExit {
            quitDetail = "ended before cmux sent quit (\(earlyExit))"
        }
        report.record("quit", exit == .exited(0), quitDetail,
                      fix: "Handle quit by closing the channel and exiting with status 0 within 2 s.")
        return report
    }

    static func launchFix(_ error: any Error, path: String) -> String {
        switch error as? RemoteLayerHelperLauncher.Failure {
        case .notAdded?: "Run cmux helper add \(path), then rerun doctor."
        case .notExecutable?: "Point at the .app bundle or an executable file with the execute bit set (chmod +x)."
        case .connect?: "Start the helper so it listens on that socket, and check the path and its permissions."
        case .socket?, .spawn?:
            "macOS refused to start it. Check the executable's architecture and that its signature verifies "
                + "(codesign --verify --strict)."
        case .notSigned?: "Sign the helper with codesign, then rerun doctor."
        case .notSealed?: "Sign with the hardened runtime (codesign --options runtime) and library validation."
        default: "Check the executable and its signature, then rerun doctor."
        }
    }

    static func signedAs(_ signer: RemoteLayerHelperSigner) -> String {
        let team = signer.teamID.map { "Team ID \($0)" } ?? "ad hoc (no Team ID)"
        return "signed as \(signer.identifier), \(team)"
    }

    /// The added row for cmux's own code, which the person's list never needs.
    static func ownRow(sample: Bool) -> (passed: Bool, detail: String, fix: String) {
        (true, sample ? "the sample cmux carries, signed as \(RemoteLayerOwnCode.sampleIdentifier) by this app's team"
            : "cmux's own code", "")
    }

    /// The added row for a file at the sample's path that is not the sample cmux ships: cmux treats it as any other code.
    static func foreignSampleRow(_ signer: RemoteLayerHelperSigner) -> (passed: Bool, detail: String, fix: String) {
        (false, "at the sample's path but not signed as \(RemoteLayerOwnCode.sampleIdentifier) by this app's team; "
            + "cmux treats it as any other helper",
         "Reinstall cmux to restore its sample, or run cmux helper add \(signer.path) to trust this file.")
    }

    /// Whether this code is the helper the person added: a re-signed or rebuilt helper is refused at launch.
    static func addedRow(_ verdict: RemoteLayerHelperVerdict, signer: RemoteLayerHelperSigner)
        -> (passed: Bool, detail: String, fix: String) {
        switch verdict {
        case .added(let entry):
            return (true, "added as \(entry.name)", "")
        case .notAdded:
            return (false, "not added to cmux; cmux refuses to start it in a pane",
                    "Run cmux helper add \(signer.path), then rerun doctor.")
        case .changed(let entry):
            if entry.teamID != signer.teamID {
                let was = entry.teamID ?? "ad hoc"
                let now = signer.teamID ?? "ad hoc"
                return (false, "Team ID mismatch: added as \(was), now signed by \(now)",
                        "Sign with Team ID \(was) again, or run cmux helper add \(signer.path) to trust the new signer.")
            }
            return (false, "rebuilt or replaced since it was added as \(entry.name); this build is not the one you added",
                    "Run cmux helper add \(signer.path) to trust this build.")
        }
    }

    private func exercise(_ probe: RemoteLayerDoctorProbe, ready: RemoteLayerMessage.Ready,
                          report: inout RemoteLayerHelperDoctorReport) async {
        let ping = await probe.ping(1, nanos: responseNanos)
        report.record("ping", ping, ping ? "matching ack" : "no matching ack within 1 s",
                      fix: "Answer ping on the main run loop with ack carrying the same sequence number.")

        var drawings: [String] = []
        var drawn = true
        for (index, size) in [(320, 200), (640, 360), (1280, 720)].enumerated() {
            let ok = await probe.draw(width: Double(size.0), height: Double(size.1), id: UInt64(index + 1), nanos: responseNanos)
            drawings.append("\(size.0)×\(size.1) \(ok ? "ok" : "failed")")
            drawn = drawn && ok
        }
        report.record("drawing", drawn, drawings.joined(separator: ", "),
                      fix: "Send resized after drawing each geometry and answer snapshot with a matching ID and correctly sized PNG.")

        var answered = 0
        // cmux resizes a shared (version 2) helper's surfaces without fences, so it has no inbox to check.
        if ready.version >= 2 {
            report.record("resize_fences", true, "not used: version 2 surfaces resize without fences", fix: "")
        } else {
            if let service = ready.fenceInbox {
                for number: UInt64 in 1...3 {
                    if await probe.fence(number, service: service, nanos: fenceNanos) { answered += 1 }
                }
        }
        report.record("resize_fences", answered == 3, ready.fenceInbox == nil ? "no fence inbox" : "\(answered)/3 answered within 100 ms",
                      fix: "Advertise a fence inbox and return each number in resized or fenceReleased before its deadline.")
        }

        // These messages are one-way. A subsequent ping checks the main loop after each transition.
        let blur = await probe.ping(2, after: .focus(.init(focused: false)), nanos: responseNanos)
        let focus = await probe.ping(3, after: .focus(.init(focused: true)), nanos: responseNanos)
        report.record("focus", blur && focus, blur && focus ? "responsive after blur and focus" : "lost responsiveness",
                      fix: "Handle both focus transitions without blocking the main run loop.")
        let inactive = await probe.ping(4, after: .activation(.init(active: false)), nanos: responseNanos)
        let active = await probe.ping(5, after: .activation(.init(active: true)), nanos: responseNanos)
        report.record("activation", inactive && active, inactive && active ? "responsive after deactivation and activation" : "lost responsiveness",
                      fix: "Handle both activation transitions without blocking the main run loop.")

        guard !probe.hasExited, let before = sample(probe.pid) else {
            report.blocked(by: "process sampling", from: "idle_cpu", throughQuit: false)
            return
        }
        let timer = DemandTimer(owner: "cmux.remote-layer.doctor.idle")
        let pause = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingOldest(1))
        defer { timer.cancel() }
        timer.schedule(after: idleDuration) { pause.continuation.finish() }
        for await _ in pause.stream {}
        guard !Task.isCancelled, !probe.hasExited, let after = sample(probe.pid), after.uptimeNanos > before.uptimeNanos else {
            report.blocked(by: "process sampling", from: "idle_cpu", throughQuit: false)
            return
        }
        let cpu = after.cpuShare(since: before)
        let memory = Double(after.physFootprint) / 1_048_576
        report.record("idle_cpu", cpu <= 0.25, String(format: "%.1f%% of one core (limit 25%%)", cpu * 100),
                      fix: "Stop polling and suspend animation while idle.")
        report.record("idle_memory", memory <= 512, String(format: "%.1f MiB footprint (limit 512 MiB)", memory),
                      fix: "Release unused layers, images and backing stores after resizing.")
    }
}
