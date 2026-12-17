import CmuxNextCompat
@testable import CmuxNextMobile
@testable import CmuxNextMobileHost
import AppKit
import Foundation
import Observation
import Testing

/// Why a Mac is offline (cmux-next-ios PROTOCOL.md "Why a Mac is offline"): before the app lets hostd go
/// for a known reason (cmux quits, the Mac sleeps, iPhone connections turned off, a sign-out) it tells
/// hostd, which says it on its signaling socket, so phones say exactly why instead of "Your Macs are
/// offline". Before this, every one of these reached phones only as a closed (or quiet) socket.
@MainActor @Suite(.serialized, .timeLimit(.minutes(1))) struct MacOfflineReasonTests {
    @Observable @MainActor final class Toggle {
        var on = true
    }

    /// A stand-in hostd: says it is online, records every stdin line (and the stdin close as `EOF`) to
    /// `record`, and answers `going_offline` with `went_offline` unless `answers` is false. The supervisor's
    /// SIGTERM after the close is ignored, so the stand-in always records the close.
    static func hostd(record: URL, answers: Bool = true) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("cmux-offline-hostd-\(UUID().uuidString).sh")
        let body = """
        #!/bin/sh
        # The supervisor closes stdin, then sends SIGTERM: end on the stdin close, so the record shows it.
        trap '' TERM
        printf '%s\\n' '{"type":"online","device_id":"device","team_id":"team"}'
        while IFS= read -r line; do
          printf '%s\\n' "$line" >> '\(record.path)'
          case "$line" in
            *'"going_offline"'*)
              reason=$(printf '%s' "$line" | /usr/bin/sed -n 's/.*"reason":"\\([a-z_]*\\)".*/\\1/p')
              if [ "\(answers)" = "true" ]; then
                printf '{"type":"went_offline","reason":"%s","noted":true}\\n' "$reason"
              fi
              ;;
          esac
        done
        printf 'EOF\\n' >> '\(record.path)'
        """
        try Data(body.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url
    }

    /// The stdin lines the stand-in recorded, as their `type` and `reason` (or `EOF`).
    static func said(_ record: URL) -> [String] {
        guard let text = try? String(contentsOf: record, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { line in
            if line == "EOF" { return "EOF" }
            guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  object["type"] as? String == "going_offline" else { return nil }
            return "going_offline:\(object["reason"] as? String ?? "?")"
        }
    }

    /// Every stdin line the stand-in recorded.
    static func lines(_ record: URL) -> [String] {
        ((try? String(contentsOf: record, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    static func until(_ condition: @MainActor () -> Bool) async throws {
        let waitDeadline63 = ContinuousClock.now + .seconds(60)
        while !condition(), ContinuousClock.now < waitDeadline63 {
            await Task.yield()
            try await Task.sleep(for: .milliseconds(10))
        }
        if !condition() { Issue.record("timed out after 60 s waiting for: !condition()") }
    }

    static let account = IPhoneHostService.Account(userID: "user", teamID: "team", teamName: nil, email: nil)

    /// An iPhone host that runs `executable` as hostd for ``account``; the Mac's sleep and wake come from `workspace`.
    static func host(executable: URL, directory: URL, workspace: NotificationCenter) -> IPhoneHostService {
        let host = IPhoneHostService(loginKeychain: LoginKeychain(), pairedStore: MobileHostPairedStore(seal: MobileHostMemoryPairingSeal()),
                                     workspace: workspace)
        host.setKeepAwake = { _ in }
        let identity = MobileHostMacIdentity.generate()
        host.dependencies = .init(executable: executable,
                                  baseURL: URL(string: "https://mobile.invalid")!, stackProjectID: "test", buildSpace: .nightly,
                                  stateDirectory: directory, accessToken: { _ in "token" },
                                  daemonSocket: { "/nonexistent/daemon.sock" }, acpmux: { nil }, fileRoots: { [] },
                                  computerName: { "Mac" }, macIdentity: { _ in identity })
        return host
    }

    /// One iPhone host serving with a stand-in hostd; `body` gets it, the toggle, the stand-in's record and the
    /// center the host hears the Mac's sleep and wake on.
    static func serving(answers: Bool = true, _ body: (IPhoneHostService, Toggle, URL, NotificationCenter) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let record = directory.appendingPathComponent("stdin.log")
        let executable = try hostd(record: record, answers: answers)
        defer { try? FileManager.default.removeItem(at: executable) }
        let toggle = Toggle(), workspace = NotificationCenter()
        let host = host(executable: executable, directory: directory, workspace: workspace)
        defer { host.stop() }
        host.follow(allowed: { toggle.on })
        host.accountChanged(account)
        try await until { host.phase == .online }
        try await body(host, toggle, record, workspace)
    }

    @Test func theWireWordsMatchHostd() {
        #expect(MobileHostOfflineReason.allCases.map(\.rawValue) == ["quit", "sleep", "connections_off", "signed_out"])
        #expect(String(decoding: MobileHostLaunch.goingOfflineLine(.connectionsOff), as: UTF8.self)
            == "{\"reason\":\"connections_off\",\"type\":\"going_offline\"}\n")
        #expect(MobileHostEvent(line: #"{"type":"went_offline","reason":"sleep","noted":true}"#) == .wentOffline(reason: .sleep, noted: true))
        #expect(MobileHostEvent(line: #"{"type":"went_offline","reason":"quit","noted":false}"#) == .wentOffline(reason: .quit, noted: false))
        #expect(MobileHostEvent(line: #"{"type":"went_offline","reason":"lunch","noted":true}"#) == nil)
    }

    /// Turning Allow iPhone Connections off: hostd hears why before its stdin closes.
    @Test func turningConnectionsOffSaysSoBeforeHostdStops() async throws {
        try await Self.serving { _, toggle, record, _ in
            toggle.on = false
            try await Self.until { Self.said(record).last == "EOF" }
            #expect(Self.said(record) == ["going_offline:connections_off", "EOF"])
        }
    }

    /// A sign-out (the account leaves this Mac): hostd hears why before its stdin closes.
    @Test func signingOutSaysSoBeforeHostdStops() async throws {
        try await Self.serving { host, _, record, _ in
            host.signOutStarted()
            host.accountChanged(nil)
            try await Self.until { Self.said(record).last == "EOF" }
            #expect(Self.said(record) == ["going_offline:signed_out", "EOF"])
        }
    }

    /// A team switch of the same account is the same Mac back at once: nothing to say.
    @Test func aTeamSwitchSaysNothing() async throws {
        #expect(IPhoneHostOffline.farewell(running: "user\u{0}team", allowed: true,
                                           account: .init(userID: "user", teamID: "other", teamName: nil, email: nil)) == nil)
        #expect(IPhoneHostOffline.farewell(running: "user\u{0}team", allowed: true,
                                           account: .init(userID: "someone", teamID: "team", teamName: nil, email: nil)) == .signedOut)
        #expect(IPhoneHostOffline.farewell(running: "user\u{0}team", allowed: false, account: Self.account) == .connectionsOff)
        #expect(IPhoneHostOffline.farewell(running: nil, allowed: false, account: nil) == nil)
        #expect(IPhoneHostOffline.owner(of: "user\u{0}team") == "user")
        #expect(IPhoneHostOffline.owner(of: "\u{0}team") == nil)
    }

    /// The quit says cmux is not open, then stops hostd.
    @Test func quittingSaysSoBeforeHostdStops() async throws {
        try await Self.serving { host, _, record, _ in
            await host.quitting()
            #expect(Self.said(record) == ["going_offline:quit"])
            host.stop()
            try await Self.until { Self.said(record).last == "EOF" }
            #expect(Self.said(record) == ["going_offline:quit", "EOF"])
        }
    }

    /// The Mac going to sleep: hostd hears it and keeps running (its socket stays half open). The wake after it
    /// says nothing more (it only re-registers, `network_changed`).
    @Test func theMacGoingToSleepSaysSoAndKeepsHostd() async throws {
        try await Self.serving { host, _, record, workspace in
            workspace.post(name: NSWorkspace.willSleepNotification, object: nil)
            try await Self.until { Self.said(record) == ["going_offline:sleep"] }
            #expect(host.phase == .online)
            workspace.post(name: NSWorkspace.didWakeNotification, object: nil)
            try await Self.until { Self.lines(record).contains(#"{"type":"network_changed"}"#) }
            #expect(Self.said(record) == ["going_offline:sleep"])
        }
    }

    /// A hostd that never answers holds the quit at most the supervisor's wait.
    @Test func aSilentHostdHoldsTheQuitOnlyItsWait() async throws {
        try await Self.serving(answers: false) { host, _, record, _ in
            let started = ContinuousClock.now
            await host.quitting()
            let waited = ContinuousClock.now - started
            #expect(Self.said(record) == ["going_offline:quit"])
            #expect(waited >= MobileHostSupervisor.offlineWait && waited < .seconds(2), "waited \(waited)")
        }
    }

    /// A hostd that exits after the line, before it answers, ends the wait then, not after the full wait.
    @Test func aHostdThatExitsEndsTheWaitAtOnce() async throws {
        let script = FileManager.default.temporaryDirectory.appendingPathComponent("cmux-offline-exit-\(UUID().uuidString).sh")
        try Data("#!/bin/sh\nprintf '%s\\n' '{\"type\":\"online\",\"device_id\":\"d\",\"team_id\":\"t\"}'\nwhile IFS= read -r line; do case \"$line\" in *going_offline*) exit 3;; esac; done\n".utf8)
            .write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        defer { try? FileManager.default.removeItem(at: script) }
        let supervisor = MobileHostSupervisor()
        let launch = MobileHostLaunch(executable: script, baseURL: URL(string: "https://example.invalid")!, teamID: "t", userID: "u",
                                      deviceID: "d", deviceName: "Mac", daemonSocket: "/tmp/cmux-test.sock",
                                      stateDirectory: URL(fileURLWithPath: "/tmp"), fileRoots: [], stackProjectID: "project")
        await supervisor.start(.init(launch: launch, accessToken: { _ in "token" }, acpmux: { nil }, log: nil,
                                     inherited: ["HOME": "/tmp", "PATH": "/usr/bin:/bin", "TMPDIR": "/tmp"]))
        for await state in supervisor.states where state.phase == .online { break }
        let started = ContinuousClock.now
        #expect(await supervisor.goingOffline(.quit) == false)
        #expect(ContinuousClock.now - started < MobileHostSupervisor.offlineWait, "the wait outlived hostd")
        await supervisor.stop()
    }

    /// The supervisor answers from hostd's `went_offline`; with no hostd it answers false at once.
    @Test func theSupervisorReportsWhetherTheServiceKeptIt() async throws {
        let none = MobileHostSupervisor()
        let started = ContinuousClock.now
        #expect(await none.goingOffline(.quit) == false)
        #expect(ContinuousClock.now - started < .milliseconds(100))
        try await Self.serving { host, _, _, _ in
            #expect(await host.supervisor.goingOffline(.signedOut) == true)
        }
    }
}
