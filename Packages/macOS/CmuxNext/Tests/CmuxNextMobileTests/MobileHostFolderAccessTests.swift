import Foundation
import Testing
@testable import CmuxNextMobile

/// `mobile.phoneFolderAccess` on hostd's stdin: hostd's `folders` link service lets phones list and
/// open this Mac's folders only while the person's switch is on.
struct MobileHostFolderAccessTests {
    @Test func lineIsExactlyTheHostProtocol() {
        #expect(String(decoding: MobileHostLaunch.phoneFolderAccessLine(enabled: true), as: UTF8.self)
            == #"{"type":"folder_access","enabled":true}"# + "\n")
        #expect(String(decoding: MobileHostLaunch.phoneFolderAccessLine(enabled: false), as: UTF8.self)
            == #"{"type":"folder_access","enabled":false}"# + "\n")
    }

    /// Every build tells each new hostd the switch before its token (no exporter needed, unlike the
    /// site-data switch), tells the running hostd each change, and replays the newest value to the
    /// next launch. A value set while no hostd runs is kept for the launch.
    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func eachHostdHearsTheSwitchAtLaunchAndOnChange(startsOn: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("folder-access-\(UUID().uuidString)")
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
        // No hostd yet: kept for the launch, sent nowhere.
        if !startsOn { await supervisor.setPhoneFolderAccess(enabled: false) }
        var states = supervisor.states.makeAsyncIterator()
        let inputs = MobileHostSupervisor.Inputs(launch: MobileHostTests.launch(executable: script),
                                                 accessToken: { _ in "test" }, acpmux: { nil }, log: nil)
        await supervisor.start(inputs)
        while let state = await states.next(), state.phase != .online {}
        await supervisor.setPhoneFolderAccess(enabled: !startsOn)
        // hostd reads its stdin in order: once it answers this line, it has read the switch's.
        await supervisor.networkChanged()
        while let state = await states.next(), state.phones.isEmpty {}
        await supervisor.stop()
        // A new hostd hears the newest value at its launch.
        await supervisor.start(inputs)
        while let state = await states.next(), state.phase != .online {}
        await supervisor.networkChanged()
        while let state = await states.next(), state.phones.isEmpty {}
        await supervisor.stop()

        let wires = try String(contentsOf: heard, encoding: .utf8).split(separator: "\n").map { line in
            try #require(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        }
        let types = wires.map { $0["type"] as? String ?? "" }
        let switches = wires.filter { $0["type"] as? String == "folder_access" }.compactMap { $0["enabled"] as? Bool }
        #expect(switches == [startsOn, !startsOn, !startsOn])
        // Each launch's first line is the switch, before its token.
        #expect(types.first == "folder_access")
        let tokens = types.indices.filter { types[$0] == "token" }
        #expect(tokens.count == 2)
        #expect(tokens.allSatisfy { $0 > 0 && types[$0 - 1] == "folder_access" })
    }
}
