import Foundation
import Testing
@testable import CmuxNextMobile

/// The mobile iPhone host's app side: hostd's status lines, the state they fold
/// into, the child's environment, the device id file, and the supervisor
/// against a stand-in hostd script.
@Suite struct MobileHostTests {
    @Test func parsesEveryHostdEvent() {
        #expect(MobileHostEvent(line: #"{"type":"connecting"}"#) == .connecting)
        #expect(MobileHostEvent(line: #"{"type":"online","device_id":"d","team_id":"t"}"#) == .online(deviceID: "d", teamID: "t"))
        #expect(MobileHostEvent(line: #"{"type":"waiting","reason":"x","retry_in_seconds":4}"#) == .waiting(reason: "x", retryInSeconds: 4))
        #expect(MobileHostEvent(line: #"{"type":"need_token"}"#) == .needToken)
        #expect(MobileHostEvent(line: #"{"type":"need_acpmux"}"#) == .needAcpmux)
        #expect(MobileHostEvent(line: #"{"type":"phone_up","session_id":"s","phone_device_id":"p","transport":"wireguard","path":"relay"}"#)
            == .phoneUp(MobileHostPhoneLink(sessionID: "s", phoneDeviceID: "p", transport: "wireguard", path: "relay")))
        #expect(MobileHostEvent(line: #"{"type":"phone_path","session_id":"s","path":"direct"}"#) == .phonePath(sessionID: "s", path: "direct"))
        #expect(MobileHostEvent(line: #"{"type":"phone_down","session_id":"s","reason":"eof"}"#) == .phoneDown(sessionID: "s", reason: "eof"))
        #expect(MobileHostEvent(line: #"{"type":"phone_media","session_id":"s","media_path":"turn"}"#) == .phoneMedia(sessionID: "s", mediaPath: "turn"))
        #expect(MobileHostEvent(line: #"{"type":"phone_media","session_id":"s","media_path":"none"}"#) == .phoneMedia(sessionID: "s", mediaPath: nil))
        #expect(MobileHostEvent(line: #"{"type":"online"}"#) == nil)
        #expect(MobileHostEvent(line: "2026-10-13 INFO not json") == nil)
    }

    @Test func stateTracksPhasesAndPhones() {
        let at = Date(timeIntervalSince1970: 1_000)
        var state = MobileHostState(phase: .connecting)
        state.apply(.online(deviceID: "d", teamID: "t"), at: at)
        #expect(state.phase == .online && state.teamID == "t" && state.deviceID == "d")
        state.apply(.phoneUp(MobileHostPhoneLink(sessionID: "a", phoneDeviceID: "p", transport: "webrtc", path: "direct")), at: at)
        state.apply(.phoneUp(MobileHostPhoneLink(sessionID: "b", phoneDeviceID: "q", transport: "wireguard", path: "relay")), at: at)
        state.apply(.phonePath(sessionID: "b", path: "direct"), at: at)
        state.apply(.phoneMedia(sessionID: "b", mediaPath: "turn"), at: at)
        #expect(state.phones.map(\.sessionID) == ["a", "b"])
        #expect(state.phones[1].mediaPath == "turn" && state.phones[0].mediaPath == nil)
        state.apply(.phoneMedia(sessionID: "b", mediaPath: nil), at: at)
        #expect(state.phones[1].mediaPath == nil)
        #expect(state.phones[1].path == "direct" && state.phones[0].since == at)
        // A signaling reconnect keeps live links; only their own down event ends them.
        state.apply(.waiting(reason: "signaling closed", retryInSeconds: 1), at: at)
        #expect(state.phase == .waiting("signaling closed") && state.phones.count == 2)
        state.apply(.phoneDown(sessionID: "a", reason: "eof"), at: at)
        #expect(state.phones.map(\.sessionID) == ["b"])
        state.reset(to: .off)
        #expect(state.phase == .off && state.phones.isEmpty)
    }

    @Test func teamIsTheSelectedOneElseThePersonalSpace() {
        #expect(MobileHostLaunch.teamID(selected: "team_1", userID: "u") == "team_1")
        #expect(MobileHostLaunch.teamID(selected: nil, userID: "u") == "personal-u")
        #expect(MobileHostLaunch.teamID(selected: "", userID: "u") == "personal-u")
    }

    @Test func environmentPointsAtTheAppsDaemonAndLeaksNothingElse() {
        let launch = Self.launch(executable: URL(fileURLWithPath: "/bin/cmux-mobile-host"))
        let environment = launch.environment(inherited: ["HOME": "/Users/me", "PATH": "/usr/bin", "TMPDIR": "/tmp/x",
                                                         "CMUX_SOCKET_PASSWORD": "secret", "CMUX_MOBILE_REFRESH_TOKEN": "nope"])
        #expect(environment["CMUX_MOBILE_CONTROL"] == "stdio")
        #expect(environment["CMUX_MOBILE_TUI_SOCKET"] == "/tmp/cmux-tui-501/cmux-app-tag.sock")
        #expect(environment["CMUX_MOBILE_TUI_SOCKET_DIR"] == "/tmp/cmux-tui-501")
        #expect(environment["CMUX_MOBILE_TUI_SESSION"] == "cmux-app-tag")
        #expect(environment["CMUX_MOBILE_TEAM_ID"] == "personal-u")
        #expect(environment["CMUX_MOBILE_OWNER_USER_ID"] == "u")
        #expect(environment["CMUX_MOBILE_FILE_ROOTS"] == "/a:/b")
        #expect(environment["HOME"] == "/Users/me")
        #expect(environment["CMUX_SOCKET_PASSWORD"] == nil)
        #expect(environment["CMUX_MOBILE_REFRESH_TOKEN"] == nil)
        #expect(environment.keys.allSatisfy { !$0.lowercased().contains("token") })
        #expect(environment["CMUX_MOBILE_AGENT_TAB_HOST"] == nil)
        var withHost = launch
        withHost.agentTabHost = "install:mac-1"
        #expect(withHost.environment(inherited: [:])["CMUX_MOBILE_AGENT_TAB_HOST"] == "install:mac-1")
        #expect(environment["CMUX_MOBILE_CHIEF_SESSION"] == nil)
        // Browser tabs only from a build that bundles the host (Release has none yet).
        #expect(environment["CMUX_MOBILE_BROWSER_HOSTS"] == nil)
        var withBrowser = launch
        withBrowser.browserHosts = true
        #expect(withBrowser.environment(inherited: [:])["CMUX_MOBILE_BROWSER_HOSTS"] == "1")
        var chief = launch
        chief.chiefSession = "cmux-chief-c39c6f72"
        #expect(chief.environment(inherited: [:])["CMUX_MOBILE_CHIEF_SESSION"] == "cmux-chief-c39c6f72")
    }

    /// Test rigs: several hidden tagged apps on one mini each set their own
    /// machine id (`CMUX_NEXT_MOBILE_MACHINE_ID`, which survives the app's
    /// launch strip), so the phone lists them as separate Macs instead of
    /// folding them into one computer. The app passes it to cmux-mobile-host
    /// as `CMUX_MOBILE_MACHINE_ID`; cmux-mobile-host validates it.
    @Test func aRigsMachineIDOverrideReachesTheHost() {
        let launch = Self.launch(executable: URL(fileURLWithPath: "/bin/cmux-mobile-host"))
        let id = "0123456789abcdef0123456789abcdef"
        #expect(launch.environment(inherited: [MobileHostLaunch.rigMachineIDKey: id])["CMUX_MOBILE_MACHINE_ID"] == id)
        #expect(launch.environment(inherited: [:])["CMUX_MOBILE_MACHINE_ID"] == nil)
        #expect(launch.environment(inherited: [MobileHostLaunch.rigMachineIDKey: ""])["CMUX_MOBILE_MACHINE_ID"] == nil)
        // The host's own name from the app's environment is not a rig knob (the launch strip removes it).
        #expect(launch.environment(inherited: ["CMUX_MOBILE_MACHINE_ID": id])["CMUX_MOBILE_MACHINE_ID"] == nil)
    }

    @Test func controlLinesAreSingleJSONLines() throws {
        let line = MobileHostLaunch.tokenLine("a.b.c")
        #expect(line.last == 0x0A)
        let object = try #require(JSONSerialization.jsonObject(with: line.dropLast()) as? [String: String])
        #expect(object == ["type": "token", "token": "a.b.c"])
        let acpmux = MobileHostLaunch.acpmuxLine(url: try #require(URL(string: "ws://127.0.0.1:4/")), token: "t")
        #expect(String(decoding: acpmux, as: UTF8.self) == #"{"token":"t","type":"acpmux","url":"ws:\/\/127.0.0.1:4\/"}"# + "\n")
    }

    @Test func deviceIDPersists() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("cmux-mobile-device-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let identity = MobileHostDeviceIdentity(directory: directory, owner: "user-a", hostUUID: { Data(repeating: 7, count: 16) })
        let first = try identity.deviceID()
        #expect(UUID(uuidString: first) != nil)
        #expect(try identity.deviceID() == first)
        let mode = try FileManager.default.attributesOfItem(atPath: identity.file.path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o600)
    }

    /// A stand-in hostd: reports online and one phone once it has a token,
    /// asks for acpmux, and exits when stdin closes (as hostd does).
    @Test(.timeLimit(.minutes(1))) func supervisorRunsHostdAndStops() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("cmux-mobile-sup-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("cmux-mobile-host")
        try """
        #!/bin/sh
        echo '{"type":"connecting"}'
        read token
        case "$token" in *'"type":"token"'*) ;; *) exit 3 ;; esac
        echo '{"type":"online","device_id":"d","team_id":"personal-u"}'
        echo '{"type":"phone_up","session_id":"s","phone_device_id":"phone","transport":"wireguard","path":"relay"}'
        while read line; do :; done
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let supervisor = MobileHostSupervisor()
        let states = supervisor.states
        await supervisor.start(.init(launch: Self.launch(executable: script), accessToken: { _ in "h.e.s" },
                                     acpmux: { nil }, log: directory.appendingPathComponent("log")))
        var reached = false
        for await state in states where state.phase == .online && state.phones.count == 1 {
            #expect(state.phones.first?.phoneDeviceID == "phone")
            reached = true
            break
        }
        #expect(reached)
        await supervisor.stop()
        #expect(await supervisor.current.phase == .off)
        #expect(await supervisor.current.phones.isEmpty)
    }

    @Test func parsesBrowserRequestsAndWritesTheAnswers() throws {
        #expect(MobileHostEvent(line: #"{"type":"need_browser","request":7,"tab":"s4","url":"https://example.com"}"#)
            == .needBrowser(request: 7, tab: "s4", url: "https://example.com"))
        #expect(MobileHostEvent(line: #"{"type":"browser_stop","tab":"s4"}"#) == .browserStop(tab: "s4"))
        #expect(MobileHostEvent(line: #"{"type":"need_browser","tab":"s4"}"#) == nil)
        let answer = try #require(String(data: MobileHostLaunch.browserLine(request: 7, port: 4567, secret: "ab"), encoding: .utf8))
        #expect(answer == #"{"addr":"127.0.0.1:4567","request":7,"secret":"ab","type":"browser"}"# + "\n")
        let gone = try #require(String(data: MobileHostLaunch.browserGoneLine(tab: "s4"), encoding: .utf8))
        #expect(gone == #"{"tab":"s4","type":"browser_gone"}"# + "\n")
    }

    @Test func parsesSurfaceRequestsAndWritesTheAnswers() throws {
        #expect(MobileHostEvent(line: #"{"type":"need_surface","request":8,"tab":"s12"}"#) == .needSurface(request: 8, tab: "s12"))
        #expect(MobileHostEvent(line: #"{"type":"surface_stop","tab":"s12"}"#) == .surfaceStop(tab: "s12"))
        #expect(MobileHostEvent(line: #"{"type":"need_surface","request":8}"#) == nil)
        let answer = try #require(String(data: MobileHostLaunch.surfaceLine(request: 8, port: 4567, secret: "ab"), encoding: .utf8))
        #expect(answer == #"{"addr":"127.0.0.1:4567","request":8,"secret":"ab","type":"surface"}"# + "\n")
        let failed = try #require(String(data: MobileHostLaunch.surfaceFailedLine(request: 8, reason: "no"), encoding: .utf8))
        #expect(failed == #"{"reason":"no","request":8,"type":"surface_failed"}"# + "\n")
        let gone = try #require(String(data: MobileHostLaunch.surfaceGoneLine(tab: "s12"), encoding: .utf8))
        #expect(gone == #"{"tab":"s12","type":"surface_gone"}"# + "\n")
    }

    /// Records what the supervisor asks of the app's browser hosts.
    final class FakeBrowserHosts: MobileHostBrowserHosting, @unchecked Sendable {
        let lock = NSLock()
        var calls: [String] = []

        func record(_ call: String) { lock.withLock { calls.append(call) } }
        func snapshot() -> [String] { lock.withLock { calls } }

        func start(tab: String, url: String, onExit: @escaping @Sendable () -> Void) async throws -> (port: UInt16, secret: String) {
            record("start \(tab) \(url)")
            return (4567, "s3cr3t")
        }
        func stop(tab: String) async { record("stop \(tab)") }
        func stopAll() async { record("stopAll") }
    }

    @Test(.timeLimit(.minutes(1))) func supervisorStartsBrowserHostsForHostd() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("cmux-mobile-br-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("cmux-mobile-host")
        let answer = directory.appendingPathComponent("answer")
        try """
        #!/bin/sh
        read token
        echo '{"type":"need_browser","request":7,"tab":"s4","url":"https://example.com/"}'
        while read line; do
          case "$line" in *'"type":"browser"'*) echo "$line" > '\(answer.path)'; break ;; esac
        done
        echo '{"type":"browser_stop","tab":"s4"}'
        echo '{"type":"online","device_id":"d","team_id":"personal-u"}'
        while read line; do :; done
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let hosts = FakeBrowserHosts()
        let supervisor = MobileHostSupervisor()
        let states = supervisor.states
        await supervisor.start(.init(launch: Self.launch(executable: script), accessToken: { _ in "h.e.s" },
                                     acpmux: { nil }, log: nil, browserHosts: hosts))
        for await state in states where state.phase == .online { break }
        let line = try String(contentsOf: answer, encoding: .utf8)
        #expect(line.contains(#""addr":"127.0.0.1:4567""#) && line.contains(#""request":7"#) && line.contains("s3cr3t"))
        #expect(hosts.snapshot().first == "start s4 https://example.com/")
        await supervisor.stop()
        #expect(hosts.snapshot().contains("stopAll"))
    }

    @Test func missingHostdIsUnavailable() async {
        let supervisor = MobileHostSupervisor()
        await supervisor.start(.init(launch: Self.launch(executable: URL(fileURLWithPath: "/nonexistent/cmux-mobile-host")),
                                     accessToken: { _ in "t" }, acpmux: { nil }, log: nil))
        if case .unavailable = await supervisor.current.phase {} else { Issue.record("expected unavailable") }
    }

    @Test func phonesGroupTheirLinkAndPresenceIDs() {
        let phones = MobileHostKnownPhone.group([
            MobileHostRegisteredDevice(deviceID: "a", kind: "phone", name: "Aziz's iPhone", updatedAt: "2026-10-13T10:00:00Z"),
            MobileHostRegisteredDevice(deviceID: "m", kind: "mac", name: "Studio"),
            MobileHostRegisteredDevice(deviceID: "b", kind: "phone", name: "Aziz's iPhone (presence)", updatedAt: "2026-10-13T11:00:00Z"),
            MobileHostRegisteredDevice(deviceID: "c", kind: "phone", name: "Old iPhone"),
        ])
        #expect(phones.map(\.name) == ["Aziz's iPhone", "Old iPhone"])
        #expect(phones[0].deviceIDs == ["a", "b"])
        #expect(phones[0].updatedAt == "2026-10-13T11:00:00Z")
        #expect(phones[0].owns("A") && !phones[0].owns("c"))
        // Two phones with one name never join: Remove must not take both.
        let twins = MobileHostKnownPhone.group([
            MobileHostRegisteredDevice(deviceID: "x", kind: "phone", name: "iPhone"),
            MobileHostRegisteredDevice(deviceID: "y", kind: "phone", name: "iPhone"),
            MobileHostRegisteredDevice(deviceID: "z", kind: "phone", name: "iPhone (presence)"),
        ])
        #expect(twins.map(\.deviceIDs) == [["x"], ["y"], ["z"]])
    }

    @Test func aRefusedDeviceIDIsAPhaseThatDropsPhones() {
        #expect(MobileHostEvent(line: #"{"type":"device_not_owned"}"#) == .deviceIDTaken)
        var state = MobileHostState(phase: .online)
        state.apply(.phoneUp(MobileHostPhoneLink(sessionID: "a", phoneDeviceID: "p", transport: "webrtc", path: "direct")), at: Date())
        state.apply(.deviceIDTaken, at: Date())
        #expect(state.phase == .deviceIDTaken && state.phones.isEmpty)
    }

    /// hostd reports a refused device id and exits 79: the supervisor shows it and does not
    /// restart hostd with the same id (the iPhone host renews the id and starts it again).
    @Test(.timeLimit(.minutes(1))) func aHostdWithARefusedDeviceIDIsNotRestartedAsIs() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("cmux-mobile-taken-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("cmux-mobile-host")
        let starts = directory.appendingPathComponent("starts")
        try """
        #!/bin/sh
        echo start >> "\(starts.path)"
        echo '{"type":"device_not_owned"}'
        exit 79
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let supervisor = MobileHostSupervisor()
        let states = supervisor.states
        await supervisor.start(.init(launch: Self.launch(executable: script), accessToken: { _ in "t" }, acpmux: { nil }, log: nil))
        for await state in states where state.phase == .deviceIDTaken { break }
        // A restart would come after the first backoff (1 s ± 20%); wait past it.
        try await Task.sleep(for: .seconds(2))
        #expect(await supervisor.current.phase == .deviceIDTaken)
        // It says whose hostd was refused, so only that account's exact id is forgotten.
        #expect(await supervisor.current.stoppedDevice == MobileHostStoppedDevice(owner: "u", deviceID: "d"))
        let runs = try String(contentsOf: starts, encoding: .utf8).split(separator: "\n").count
        #expect(runs == 1)
        await supervisor.stop()
    }

    @Test func aRemovalIsAPhaseThatDropsPhones() {
        #expect(MobileHostEvent(line: #"{"type":"removed"}"#) == .removed)
        var state = MobileHostState(phase: .online)
        state.apply(.phoneUp(MobileHostPhoneLink(sessionID: "a", phoneDeviceID: "p", transport: "webrtc", path: "direct")), at: Date())
        state.apply(.removed, at: Date())
        #expect(state.phase == .removed && state.phones.isEmpty)
    }

    @Test func theRemovalMarkerForgetsTheDeviceAndHoldsPerAccount() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("cmux-mobile-removed-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let identity = MobileHostDeviceIdentity(directory: directory, owner: "u", hostUUID: { Data(repeating: 7, count: 16) })
        let other = MobileHostDeviceIdentity(directory: directory, owner: "v", hostUUID: { Data(repeating: 7, count: 16) })
        let first = try identity.deviceID()
        let othersID = try other.deviceID()
        let marker = MobileHostRemovalMarker(directory: directory)
        #expect(marker.account() == nil)
        try marker.record(account: "u\u{0}personal-u", identity: identity)
        #expect(marker.account() == "u\u{0}personal-u")
        // Allowing again registers a new device; another account's id is untouched.
        #expect(try identity.deviceID() != first)
        #expect(try other.deviceID() == othersID)
        marker.clear()
        #expect(marker.account() == nil)
    }

    /// hostd reports a removal and exits 78: the supervisor shows it and never restarts.
    @Test(.timeLimit(.minutes(1))) func aRemovedHostdIsNotRestarted() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("cmux-mobile-rm-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("cmux-mobile-host")
        let starts = directory.appendingPathComponent("starts")
        try """
        #!/bin/sh
        echo start >> "\(starts.path)"
        echo '{"type":"removed"}'
        exit 78
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let supervisor = MobileHostSupervisor()
        let states = supervisor.states
        await supervisor.start(.init(launch: Self.launch(executable: script), accessToken: { _ in "t" }, acpmux: { nil }, log: nil))
        for await state in states where state.phase == .removed { break }
        // A restart would come after the first backoff (1 s ± 20%); wait past it.
        try await Task.sleep(for: .seconds(2))
        #expect(await supervisor.current.phase == .removed)
        let runs = try String(contentsOf: starts, encoding: .utf8).split(separator: "\n").count
        #expect(runs == 1)
        await supervisor.stop()
    }

    /// I29: the app's session ended on its own. `signOff` asks hostd to tell the service (`signed_out`), waits for its
    /// answer, and hostd exits 80: the supervisor shows off and never restarts it (a restart would come online with the
    /// old token and clear the phone's "signed out").
    @Test(.timeLimit(.minutes(1))) func aSignedOutHostdTellsTheServiceAndIsNotRestarted() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("cmux-mobile-out-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("cmux-mobile-host")
        let starts = directory.appendingPathComponent("starts")
        try """
        #!/bin/sh
        echo start >> "\(starts.path)"
        echo '{"type":"connecting"}'
        read token
        echo '{"type":"online","device_id":"d","team_id":"personal-u"}'
        while read line; do
          case "$line" in *'"type":"signed_out"'*) echo '{"type":"signed_out_sent","sent":true}'; exit 80 ;; esac
        done
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let supervisor = MobileHostSupervisor()
        let states = supervisor.states
        await supervisor.start(.init(launch: Self.launch(executable: script), accessToken: { _ in "t" }, acpmux: { nil }, log: nil))
        for await state in states where state.phase == .online { break }
        #expect(await supervisor.signOff())
        // A restart would come after the first backoff (1 s ± 20%); wait past it.
        try await Task.sleep(for: .seconds(2))
        #expect(await supervisor.current.phase == .off)
        let runs = try String(contentsOf: starts, encoding: .utf8).split(separator: "\n").count
        #expect(runs == 1)
        await supervisor.stop()
    }

    /// With no hostd running, `signOff` says nothing went out at once (it never waits on a process that is not there).
    @Test(.timeLimit(.minutes(1))) func signingOffWithNoHostdSendsNothing() async {
        #expect(await MobileHostSupervisor().signOff() == false)
    }

    /// I29: a hostd killed after it served (a crash, a kill -9) is back online within seconds, at the first restart delay.
    @Test(.timeLimit(.minutes(1))) func aKilledHostdIsBackWithinSeconds() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("cmux-mobile-kill-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("cmux-mobile-host")
        let starts = directory.appendingPathComponent("starts")
        // The first run serves past the settle time (healthyOnline, 5 s), then is killed; the second stays up.
        try """
        #!/bin/sh
        echo start >> "\(starts.path)"
        echo '{"type":"connecting"}'
        read token
        echo '{"type":"online","device_id":"d","team_id":"personal-u"}'
        if [ "$(wc -l < "\(starts.path)")" -eq 1 ]; then sleep 6; kill -9 $$; fi
        while read line; do :; done
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let supervisor = MobileHostSupervisor()
        let states = supervisor.states
        await supervisor.start(.init(launch: Self.launch(executable: script), accessToken: { _ in "t" }, acpmux: { nil }, log: nil))
        for await state in states where state.phase == .online { break }
        var killedAt: ContinuousClock.Instant?
        for await state in states {
            if killedAt == nil, state.phase != .online { killedAt = .now }
            if killedAt != nil, state.phase == .online { break }
        }
        let back = try #require(killedAt).duration(to: .now)
        #expect(back < .seconds(4), "a killed hostd came back after \(back)")
        let runs = try String(contentsOf: starts, encoding: .utf8).split(separator: "\n").count
        #expect(runs == 2)
        await supervisor.stop()
    }

    /// termqa (cmux-next-ios round 4): hostd killed every 13-45 s came back after 7, 16,
    /// 32 and 61 s, because only a minute-long run reset the restart backoff. A run
    /// that reached the service and stayed up a few seconds is not a crash loop:
    /// the next restart is at the first delay, so phones reconnect within seconds.
    @Test func aRunThatCameOnlineRestartsAtTheFirstDelay() {
        let start = Date(timeIntervalSince1970: 1_000)
        func at(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }
        // Online after 1 s, killed 12 s later: healthy.
        #expect(MobileHostSupervisor.resetsBackoff(started: start, online: at(1), ended: at(13)))
        // Never online: a crash loop keeps backing off.
        #expect(!MobileHostSupervisor.resetsBackoff(started: start, online: nil, ended: at(13)))
        // Online, then gone within the settle time: still a crash loop.
        #expect(!MobileHostSupervisor.resetsBackoff(started: start, online: at(1), ended: at(3)))
        // A minute up resets whatever it did.
        #expect(MobileHostSupervisor.resetsBackoff(started: start, online: nil, ended: at(60)))
    }

    @Test func dropPhoneIsOneControlLine() {
        #expect(String(decoding: MobileHostLaunch.dropPhoneLine("p1"), as: UTF8.self) == #"{"phone_device_id":"p1","type":"drop_phone"}"# + "\n")
    }

    /// Each phone's own acpmux credential reaches hostd as one `phone_credentials` line, and the
    /// phone's record name is one acpmux accepts (`session_name::validate`).
    @Test func phoneCredentialsAreOneControlLine() {
        #expect(String(decoding: MobileHostLaunch.phoneCredentialsLine(["p1": "tok"]), as: UTF8.self)
            == #"{"credentials":{"p1":"tok"},"type":"phone_credentials"}"# + "\n")
        #expect(MobileHostPairedDevices.acpmuxRecordName("AB/C d-1") == "phone-abcd-1")
        #expect(MobileHostPairedDevices.acpmuxRecordName(String(repeating: "a", count: 200)).count == 80)
    }

    /// The Feed's open requests reach hostd as one `needs_you` line (#33818), the whole set.
    @Test func needsYouIsOneControlLine() throws {
        let request = MobileHostNeedsYouRequest(
            id: "fi_a", title: "Spaces switcher", body: "acme/app#30817", kind: "review", source: "GitHub",
            url: URL(string: "https://github.com/acme/app/pull/30817"), createdAt: Date(timeIntervalSince1970: 1_700_000_000))
        let line = MobileHostLaunch.needsYouLine([request])
        #expect(line.last == 0x0A)
        let object = try #require(try JSONSerialization.jsonObject(with: line) as? [String: Any])
        #expect(object["type"] as? String == "needs_you")
        let items = try #require(object["items"] as? [[String: Any]])
        #expect(items.count == 1)
        #expect(items[0]["id"] as? String == "fi_a")
        #expect(items[0]["title"] as? String == "Spaces switcher")
        #expect(items[0]["url"] as? String == "https://github.com/acme/app/pull/30817")
        #expect(items[0]["created_at_ms"] as? Int == 1_700_000_000_000)
        #expect(String(decoding: MobileHostLaunch.needsYouLine([]), as: UTF8.self) == #"{"items":[],"type":"needs_you"}"# + "\n")
    }

    /// ask-87d30da8e5: the Mac's theme and wallpaper reach hostd as one `appearance` line, which
    /// `cmux-mobile-host` `appearance.rs` parses (its `the_control_line_parses_with_defaults`).
    @Test func appearanceLineCarriesTheThemeAndThePhoneCopyOfTheWallpaper() throws {
        let palette = (0..<16).map { String(format: "#%02x%02x%02x", $0, $0, $0) }
        let shown = MobileHostAppearance(
            background: "#1e1e2e", foreground: "#cdd6f4", palette: palette, selectionBackground: "#585b70",
            accent: "magenta", backgroundOpacity: 0.9, wallpaper: URL(fileURLWithPath: "/tmp/phone-wallpaper/a.jpg"),
            wallpaperTintOpacity: 0.62)
        let line = MobileHostLaunch.appearanceLine(shown)
        #expect(line.last == 0x0A)
        let object = try #require(try JSONSerialization.jsonObject(with: line) as? [String: Any])
        #expect(object["type"] as? String == "appearance")
        let theme = try #require(object["theme"] as? [String: Any])
        #expect(theme["background"] as? String == "#1e1e2e")
        #expect((theme["palette"] as? [String])?.count == 16)
        #expect(theme["selection_background"] as? String == "#585b70")
        #expect(theme["cursor"] == nil)
        #expect(theme["accent"] as? String == "magenta")
        #expect(theme["background_opacity"] as? Double == 0.9)
        let wallpaper = try #require(object["wallpaper"] as? [String: Any])
        #expect(wallpaper["path"] as? String == "/tmp/phone-wallpaper/a.jpg")
        #expect(wallpaper["tint_opacity"] as? Double == 0.62)
        // No picture: no wallpaper key, and the phone shows the theme's plain background.
        var plain = shown
        plain.wallpaper = nil
        let bare = try #require(try JSONSerialization.jsonObject(with: MobileHostLaunch.appearanceLine(plain)) as? [String: Any])
        #expect(bare["wallpaper"] == nil)
        // No terminal theme lines: no terminal key (hostd keeps the phone on the chrome's colors).
        #expect(bare["terminal"] == nil)
        var withTerminal = shown
        withTerminal.terminal = ["background = #2b0b3f", "foreground = #f9e79f", "palette = 0=#3d1458"]
        let themed = try #require(try JSONSerialization.jsonObject(with: MobileHostLaunch.appearanceLine(withTerminal)) as? [String: Any])
        #expect(themed["terminal"] as? [String] == withTerminal.terminal)
    }

    /// The rest of the Mac's look rides the same line as `look`, only the fields set, in the shape
    /// `cmux-mobile-host` `appearance.rs` `sanitize_look` reads; none set sends no `look`.
    @Test func appearanceLineCarriesTheLookFieldsThatAreSet() throws {
        let palette = (0..<8).map { String(format: "#%02x%02x%02x", $0, $0, $0) }
        var shown = MobileHostAppearance(background: "#000000", foreground: "#ffffff", palette: palette)
        let bare = try #require(try JSONSerialization.jsonObject(with: MobileHostLaunch.appearanceLine(shown)) as? [String: Any])
        #expect(bare["look"] == nil)
        shown.look = MobileHostAppearance.Look()
        let empty = try #require(try JSONSerialization.jsonObject(with: MobileHostLaunch.appearanceLine(shown)) as? [String: Any])
        #expect(empty["look"] == nil)
        shown.look = MobileHostAppearance.Look(
            chromeStyle: "two-tone", hue: 0.25, saturation: 1.5, glassTransparency: 0.4, sidebarSurface: "separate",
            terminalFontFamily: "JetBrains Mono", terminalFontSize: 13, chatColors: ["sent": "#0A84FF", "receivedText": "#FFFFFF"],
            groupPalette: "gradient")
        let object = try #require(try JSONSerialization.jsonObject(with: MobileHostLaunch.appearanceLine(shown)) as? [String: Any])
        let look = try #require(object["look"] as? [String: Any])
        #expect(look["chrome_style"] as? String == "two-tone")
        #expect(look["hue"] as? Double == 0.25)
        #expect(look["saturation"] as? Double == 1.5)
        #expect(look["glass_transparency"] as? Double == 0.4)
        #expect(look["sidebar_surface"] as? String == "separate")
        let font = try #require(look["terminal_font"] as? [String: Any])
        #expect(font["family"] as? String == "JetBrains Mono")
        #expect(font["size"] as? Double == 13)
        #expect(look["chat"] as? [String: String] == ["sent": "#0A84FF", "received_text": "#FFFFFF"])
        #expect(look["groups"] as? [String: String] == ["palette": "gradient"])
    }

    @Test func directoryListsAndRemovesWithTheBearerToken() async throws {
        let base = try #require(URL(string: "https://cmuxMobile.test"))
        let log = RequestLog()
        let directory = MobileHostDeviceDirectory(baseURL: base, buildSpace: .nightly) { request in
            await log.add(request)
            if request.httpMethod == "DELETE" {
                return (Data(), request.url?.lastPathComponent == "b" ? 404 : 200)
            }
            let body = #"{"devices":[{"deviceId":"a","kind":"phone","name":"P"},{"deviceId":"b","kind":"phone","name":"P (presence)"}]}"#
            return (Data(body.utf8), 200)
        }
        let phones = try await directory.phones(token: "tok")
        #expect(phones.count == 1)
        try await directory.remove(try #require(phones.first), token: "tok")
        let requests = await log.requests
        #expect(requests.map { "\($0.httpMethod ?? "GET") \($0.url?.path ?? "")" } == ["GET /v1/me/devices", "DELETE /v1/devices/a", "DELETE /v1/devices/b"])
        #expect(requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "Bearer tok" })
        let failing = MobileHostDeviceDirectory(baseURL: base, buildSpace: .nightly) { _ in (Data(), 502) }
        await #expect(throws: MobileHostDeviceDirectory.Failure.status(502)) { try await failing.phones(token: "tok") }
    }

    static func launch(executable: URL) -> MobileHostLaunch {
        MobileHostLaunch(executable: executable, baseURL: URL(fileURLWithPath: "/dev/null"), teamID: "personal-u", userID: "u",
                      deviceID: "d", deviceName: "Mac", daemonSocket: "/tmp/cmux-tui-501/cmux-app-tag.sock",
                      stateDirectory: URL(fileURLWithPath: "/tmp/cmux-mobile-state"), fileRoots: ["/a", "/b"], stackProjectID: "p")
    }
}

/// Requests a test directory saw, in order.
actor RequestLog {
    private(set) var requests: [URLRequest] = []
    func add(_ request: URLRequest) { requests.append(request) }
}

