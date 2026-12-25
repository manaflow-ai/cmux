import AppKit
@testable import CmuxNextRemoteLayerPane
import CmuxNextWakeupsTestSupport
import CmuxNextCompat
import CmuxRemoteLayerWire
import Testing

@MainActor @Suite(.serialized)
struct RemoteLayerRuntimeLifecycleTests {
    typealias Stand = RemoteLayerPaneSessionTests

    @Test func signedDefaultAndPersonOverridePersistWithoutChangingAccess() async throws {
        let path = try RemoteLayerHelperAccessTests.helper("watch", access: "see", background: true)
        let code = try RemoteLayerCode.file(path).get()
        let storage = RemoteLayerHelperApprovals.Storage.memory()
        let approvals = RemoteLayerHelperApprovals(storage: storage)
        let entry = await approvals.add(code.signer, name: "Watch", access: .see)
        let panes = RemoteLayerPanes(approvals: approvals)
        let initial = await panes.check(path: path)
        #expect(initial.background)
        #expect(initial.json["open_at_launch"] as? Bool == true)
        #expect(RemoteLayerHelperStanding.of(code, verdict: approvals.verdict(for: code)).openAtLaunch == true)
        await approvals.setOpenAtLaunch(entry.id, to: false)
        #expect(await panes.startBackground(entry) == false)
        #expect(panes.runtimes.isEmpty)
        approvals.waitForSaves()
        let reloaded = RemoteLayerHelperApprovals(storage: storage)
        let stored = await reloaded.all().first
        #expect(stored?.openAtLaunch == false)
        #expect(stored?.access == .see)
        #expect(RemoteLayerHelperStanding.of(code, verdict: reloaded.verdict(for: code)).openAtLaunch == false)
        let alias = URL(filePath: path).deletingLastPathComponent().appending(path: "alias")
        try FileManager.default.createSymbolicLink(atPath: alias.path, withDestinationPath: path)
        let first = await panes.runtime(for: .launch(path: path, arguments: ["a"]))
        let other = await panes.runtime(for: .launch(path: alias.path, arguments: ["b"]))
        #expect(first === other)
    }

    @Test func absentFlagDefaultsOffAndUnsealedCodeNeverRunsUnattended() async throws {
        let approvals = RemoteLayerHelperApprovals(storage: .memory())
        for sealed in [true, false] {
            let path = try RemoteLayerHelperAccessTests.helper("plain", access: nil, sealed: sealed)
            let code = try RemoteLayerCode.file(path).get()
            let entry = await approvals.add(code.signer, name: "Plain")
            let panes = RemoteLayerPanes(approvals: approvals)
            #expect(await panes.startBackground(entry) == false)
            await approvals.setOpenAtLaunch(entry.id, to: true)
            let standing = RemoteLayerHelperStanding.of(code, verdict: approvals.verdict(for: code))
            #expect(standing.openAtLaunch == (sealed ? true : nil))
            if !sealed { #expect(await panes.startBackground(entry) == false) }
        }
    }

    @Test func awayReasonsOverlapAndLateLaunchGetsCurrentState() async throws {
        let panes = RemoteLayerPanes()
        let app = NotificationCenter()
        let workspace = NotificationCenter()
        panes.lifecycle.start(panes, presence: AppPresence(app: app, workspace: workspace))
        app.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        workspace.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        let launcher = Stand.StandInLauncher()
        let runtime = RemoteLayerHelperRuntime(source: Stand.source, launcher: launcher)
        panes.runtimes["watch"] = runtime
        panes.lifecycle.configure(runtime)
        #expect(runtime.active && runtime.idle)
        try await runtime.startInBackground()
        let helper = try #require(launcher.helpers.first)
        helper.send(.ready(.init(pid: 0, name: "Watch")))
        try await Stand.until { runtime.ready != nil }
        workspace.post(name: NSWorkspace.willSleepNotification, object: nil)
        workspace.post(name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        workspace.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        workspace.post(name: NSWorkspace.didWakeNotification, object: nil)
        #expect(runtime.idle)
        workspace.post(name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        app.post(name: NSApplication.didResignActiveNotification, object: nil)
        #expect(!runtime.idle && !runtime.active)
        let start = ContinuousClock.now
        await panes.prepareForQuit()
        #expect(start.duration(to: .now) >= .milliseconds(1900))
        try await Stand.until { helper.messages.contains(.quit) }
        let events = helper.messages.compactMap { message -> RemoteLayerMessage.LifecycleEvent? in
            if case .lifecycle(let life) = message { return life.event }
            return nil
        }
        #expect(events == [.appearance, .cmuxActive, .idle, .resumed, .cmuxInactive, .willQuit])
        #expect(!runtime.supervising && !runtime.isRunning)
    }

    @Test func crashesBackOffWithNoPaneAndRemovalCancelsRetry() async throws {
        let clock = ManualClock()
        let launcher = Stand.StandInLauncher()
        let runtime = RemoteLayerHelperRuntime(source: Stand.source, launcher: launcher, clock: clock)
        let panes = RemoteLayerPanes()
        panes.runtimes["watch"] = runtime
        try await runtime.startInBackground()
        for (index, seconds) in [1, 2, 4].enumerated() {
            launcher.exit(.signaled(11))
            let due = clock.now.offset + .seconds(seconds)
            try await Stand.until { clock.sleeperDeadlines.contains { $0.offset == due } }
            #expect(launcher.helpers.count == index + 1)
            if index == 2 { _ = panes.restartTabs(showing: "/Applications/Stand In.app") }
            clock.advance(by: .seconds(seconds))
            if index < 2 { try await Stand.until { runtime.isRunning && launcher.helpers.count == index + 2 } }
        }
        #expect(!runtime.supervising && !runtime.isRunning)
        #expect(launcher.helpers.count == 3)
    }

    @Test func cleanExitStopsSupervision() async throws {
        let launcher = Stand.StandInLauncher()
        let runtime = RemoteLayerHelperRuntime(source: Stand.source, launcher: launcher)
        try await runtime.startInBackground()
        launcher.exit(.exited(0))
        try await Stand.until { !runtime.isRunning }
        #expect(!runtime.supervising)
    }
}

extension RemoteLayerRuntimeLifecycleTests {
    /// A signed executable, launched through the same stopped-child admission and
    /// daemon handover as the app. It only opens a pane after reading its grant.
    @Test func headlessGrantSurvivesARequestedPaneAndRevocation() async throws {
        guard try RemoteLayerSealedHelperTests.thisMacSealsProcesses() else { return }
        let host = #"""
        #include <stdio.h>
        #include <string.h>
        #include <unistd.h>
        int main(void) {
            FILE *input = fdopen(dup(3), "r");
            char line[8192];
            if (!fgets(line, sizeof(line), input) || !strstr(line, "control")) return 1;
            dprintf(3, "{\"t\":\"ready\",\"version\":2,\"name\":\"Monitor\",\"pid\":%d}\n", getpid());
            dprintf(3, "{\"t\":\"surface.request\",\"args\":[\"history\"],\"title\":\"Recent\"}\n");
            while (fgets(line, sizeof(line), input)) {
                if (strstr(line, "accessChanged") && strstr(line, "none"))
                    dprintf(3, "{\"t\":\"surface.request\",\"args\":[\"revoked\"]}\n");
            }
            return 0;
        }
        """#
        let path = try RemoteLayerHelperAccessTests.helper("watch", access: "control", background: true, host: host)
        let signer = try RemoteLayerCode.file(path).get().signer
        let panes = RemoteLayerPanes()
        let told = RemoteLayerHelperAccessTests.Told()
        panes.helpers.handover = told.handover
        let entry = await panes.approvals.add(signer, name: "Monitor", access: .control)
        var requests: [RemoteLayerHelperSource] = []
        panes.onSurfaceRequest = { [weak panes] source in
            requests.append(source)
            if requests.count == 1 { panes?.prepare("recent", source: source) }
        }
        #expect(await panes.startBackground(entry))
        let runtime = try #require(panes.runtimes.values.first)
        defer { runtime.stop() }
        try await Stand.until { panes.sessions["recent"]?.helloSent == true }
        let session = try #require(panes.sessions["recent"])
        let pid = try #require(runtime.handle?.pid)
        #expect(session.pid == pid && session.runtime === runtime && session.surfaceHidden)
        #expect(session.title == "Recent" && session.view.paneMoreMenuItems().first?.state == .on)
        #expect(requests == [.launch(path: path, arguments: ["history"])])
        #expect(panes.helpers.grant(of: pid)?.access == .control)
        #expect(session.access.facts?.socket == "/tmp/cmux-test.sock")
        panes.close("recent")
        #expect(runtime.surfaces.isEmpty && runtime.isRunning)
        #expect(panes.helpers.grant(of: pid)?.access == .control)
        await panes.approvals.setAccess(entry.id, to: nil)
        await panes.rereadAccess()
        try await Stand.until { requests.count == 2 }
        #expect(requests.last == .launch(path: path, arguments: ["revoked"]))
        #expect(panes.helpers.grant(of: pid) == nil)
        #expect(runtime.handle?.facts == nil)
        #expect(runtime.handle?.pid == pid)
    }
}

extension RemoteLayerRuntimeLifecycleTests {
    @Test func disabledLaunchIsRecheckedAtSpawnAndNeverRunsTheChild() async throws {
        let path = try RemoteLayerHelperAccessTests.helper("watch", access: nil, background: true)
        let signer = try RemoteLayerCode.file(path).get().signer
        let panes = RemoteLayerPanes()
        let entry = await panes.approvals.add(signer, name: "Watch")
        var launcher = RemoteLayerHelperLauncher(running: panes.helpers, approvals: panes.approvals)
        launcher.backgroundID = entry.id
        await panes.approvals.setOpenAtLaunch(entry.id, to: false)
        do {
            _ = try await launcher.start(.launch(path: path, arguments: []))
            Issue.record("started a helper after its launch grant was removed")
        } catch RemoteLayerHelperLauncher.Failure.backgroundDisabled {}
        #expect(panes.helpers.current.isEmpty)
    }

    @Test func aCrashReopensSurvivingSurfacesAndTheirLastState() async throws {
        let clock = ManualClock()
        let launcher = Stand.StandInLauncher()
        let runtime = RemoteLayerHelperRuntime(source: Stand.source, launcher: launcher, clock: clock)
        try await runtime.startInBackground()
        defer { runtime.stop() }
        let open = runtime.backgroundGreeting
        let pane = try await runtime.registerSurface(id: "panel", args: ["activity"], onMessage: { _ in }, onClose: { _ in })
        pane.channel.send(.hello(open))
        let hidden = RemoteLayerMessage.surfaceState(.init(id: "panel", state: .hidden, reason: .appHidden))
        pane.channel.send(hidden)
        let first = try #require(launcher.helpers.first)
        first.send(.ready(.init(pid: 0, name: "Watch")))
        try await Stand.until { first.messages.contains(hidden) }
        launcher.exit(.signaled(11))
        try await Stand.until { StandReady.asleep(clock, until: .seconds(1)) }
        clock.advance(by: .seconds(1))
        try await Stand.until { launcher.helpers.count == 2 && runtime.isRunning }
        let second = try #require(launcher.helpers.last)
        second.send(.ready(.init(pid: 0, name: "Watch")))
        try await Stand.until { second.messages.contains(hidden) }
        let reopened = second.messages.compactMap { message -> RemoteLayerMessage.SurfaceOpen? in
            if case .surfaceOpen(let value) = message { return value }
            return nil
        }
        #expect(reopened.map(\.id) == ["panel"])
        #expect(reopened.first?.args == ["activity"])
        #expect(reopened.first?.geometry == open.geometry)
        pane.channel.close()
    }

    typealias StandReady = RemoteLayerPaneReadyTests
}

extension RemoteLayerRuntimeLifecycleTests {
    /// Use This Build moves the running helper from its unapproved `launch:` key to the added helper's key, replacing an
    /// older approved process, so later tabs join the accepted build (PR #86827 review).
    @Test func acceptedBuildMovesToAddedKey() async throws {
        let panes = RemoteLayerPanes()
        let older = RemoteLayerHelperRuntime(source: Stand.source, launcher: Stand.StandInLauncher())
        let accepted = RemoteLayerHelperRuntime(source: Stand.source, launcher: Stand.StandInLauncher())
        panes.runtimes["added:watch"] = older
        panes.runtimes["launch:/Applications/Stand In.app/Contents/MacOS/Stand In"] = accepted
        panes.adopt(accepted, helperID: "watch")
        #expect(panes.runtimes.count == 1)
        #expect(panes.runtimes["added:watch"] === accepted)
        #expect(accepted.helperID == "watch")
        // Accepting again keeps the one entry.
        panes.adopt(accepted, helperID: "watch")
        #expect(panes.runtimes.count == 1 && panes.runtimes["added:watch"] === accepted)
    }
}
