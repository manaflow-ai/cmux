import Foundation
import Testing
@testable import CmuxNextMobile

/// Starting cmux from a phone, the app's half (cmux-next-ios PROTOCOL.md "Starting cmux from a phone"):
/// the control line, its replay to each hostd, the folder hostd gets, the devices line's names, and the
/// `standby_state` hostd answers.
struct MobileHostStandbyTests {
    @Test func theLineAndTheFolderAreTheProtocols() throws {
        let on = try #require(JSONSerialization.jsonObject(with: MobileHostLaunch.standbyLine(enabled: true)) as? [String: Any])
        #expect(on["type"] as? String == "standby")
        #expect(on["enabled"] as? Bool == true)
        #expect(MobileHostLaunch.standbyLine(enabled: false).last == 0x0A)
        let home = URL(fileURLWithPath: "/Users/someone", isDirectory: true)
        #expect(MobileHostStandby.directory(home: home, bundleID: "com.cmuxterm.app.debug.tag").path
            == "/Users/someone/Library/Application Support/cmux-mobile-standby/com.cmuxterm.app.debug.tag")
    }

    @Test func hostdGetsTheFolderOnlyWhenTheAppHasOne() {
        var launch = MobileHostTests.launch(executable: URL(fileURLWithPath: "/bin/true"))
        #expect(launch.environment(inherited: [:])["CMUX_MOBILE_STANDBY_DIR"] == nil)
        launch.standbyDirectory = URL(fileURLWithPath: "/tmp/standby", isDirectory: true)
        #expect(launch.environment(inherited: [:])["CMUX_MOBILE_STANDBY_DIR"] == "/tmp/standby")
    }

    @Test func theDevicesLineNamesEachPhone() throws {
        var devices = MobileHostPairedDevices(userID: "u")
        devices.approve(MobileHostPairRequest(phoneDeviceID: "phone-1", name: "Aziz's iPhone", identityKey: "04aa", approvalKey: "04bb"),
                        at: Date(timeIntervalSince1970: 5))
        let wire = try #require(JSONSerialization.jsonObject(with: MobileHostLaunch.devicesLine(devices)) as? [String: Any])
        let rows = try #require(wire["devices"] as? [[String: Any]])
        #expect(rows.first?["name"] as? String == "Aziz's iPhone")
    }

    @Test func hostdsStateLineDecodes() throws {
        let line = #"{"type":"standby_state","state":"on","reason":null,"last_wake":{"atMs":5000,"phoneDeviceId":"p","name":"Phone","result":"refused","reason":"stale"}}"#
        let event = try #require(MobileHostEvent(line: line))
        #expect(event == .standbyState(MobileHostStandby(state: .on, lastWake: .init(atMs: 5000, phoneDeviceId: "p", name: "Phone",
                                                                                     result: .refused, reason: "stale"))))
        #expect(MobileHostEvent(line: #"{"type":"standby_state","state":"failed","reason":"no_app","last_wake":null}"#)
            == .standbyState(MobileHostStandby(state: .failed, reason: "no_app")))
        #expect(MobileHostEvent(line: #"{"type":"standby_state","state":"maybe"}"#) == nil)
        var state = MobileHostState(phase: .online)
        state.apply(.standbyState(MobileHostStandby(state: .on)), at: Date())
        #expect(state.standby?.state == .on)
    }

    /// The setting replays to each hostd after its devices line, and a change reaches the running one.
    @Test(.timeLimit(.minutes(1)))
    func theSwitchReplaysToEachHostdAndFollowsChanges() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("standby-switch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("host")
        let heard = directory.appendingPathComponent("heard")
        try """
        #!/bin/sh
        while IFS= read -r line; do
          printf '%s\\n' "$line" >> "\(heard.path)"
          case "$line" in
            *'"type":"token"'*)
              echo '{"type":"online","device_id":"d","team_id":"t"}' ;;
            *'"type":"network_changed"'*)
              echo '{"type":"phone_up","session_id":"s","phone_device_id":"phone","transport":"wireguard","path":"relay"}' ;;
          esac
        done
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let supervisor = MobileHostSupervisor()
        await supervisor.setStandby(enabled: true, directory: nil)
        var states = supervisor.states.makeAsyncIterator()
        await supervisor.start(.init(launch: MobileHostTests.launch(executable: script), accessToken: { _ in "test" },
                                     acpmux: { nil }, log: nil))
        while let state = await states.next(), state.phase != .online {}
        await supervisor.setStandby(enabled: false, directory: nil)
        await supervisor.networkChanged()
        while let state = await states.next(), state.phones.isEmpty {}
        await supervisor.stop()
        let switches = try String(contentsOf: heard, encoding: .utf8).split(separator: "\n").compactMap { line -> Bool? in
            guard let wire = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  wire["type"] as? String == "standby" else { return nil }
            return wire["enabled"] as? Bool
        }
        #expect(switches == [true, false])
    }

    /// Turned off with no hostd running, the app removes the key and `standby.json` itself, so the helper
    /// stops holding the socket; the wake record stays.
    @Test func offWithNoHostdClearsTheFiles() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("standby-clear-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for name in ["standby-key", "standby.json", "wakes.jsonl"] {
            try Data("x".utf8).write(to: directory.appendingPathComponent(name))
        }
        let supervisor = MobileHostSupervisor()
        await supervisor.setStandby(enabled: true, directory: directory)
        await supervisor.setStandby(enabled: false, directory: directory)
        let left = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
        #expect(left == ["wakes.jsonl"])
    }
}
