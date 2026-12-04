@testable import CmuxNextServer
@testable import CmuxNextMacScreen
import Testing

/// More › Open Terminal on NAME in a Screen Sharing tab finds the machine the screen is: the joined machine
/// of the hub record's `machineId` first, its open server session when it has one, then one machine of that
/// name. Leo, 2026-11-29: "we should be able to just send commands to the remote machine by default".
struct ViewedMachineTests {
    private static let studio = JoinedMachine(id: "machine_s1", name: "Studio", state: .online, platform: "macos", hostname: "studio.local")
    private static let vm = JoinedMachine(id: "machine_h2", name: "hetzner-2", state: .online, platform: "linux", hostname: "hetzner-2")
    private let connected: [(id: String, name: String?)] = [(id: "srv-1", name: "builder"), (id: "cloud-9", name: "Cloud Box")]

    @Test func theRecordsMachineIDWinsOverItsName() {
        let match = ViewedMachine.match(name: "Renamed", machineID: "machine_s1", joined: [Self.studio, Self.vm], connected: connected)
        #expect(match == .joined(Self.studio))
    }

    @Test func aJoinedMachineAlreadyOpenIsReachedThroughItsSession() {
        let match = ViewedMachine.match(name: "Studio", machineID: "machine_s1", joined: [Self.studio],
                                        connected: connected + [(id: "server-studio", name: "Studio")],
                                        joinedByMachine: ["server-studio": "machine_s1"])
        #expect(match == .connected("server-studio"))
    }

    @Test func byNameOrHostnameWhenTheRecordNamesNoMachine() {
        #expect(ViewedMachine.match(name: "HETZNER-2", machineID: nil, joined: [Self.studio, Self.vm], connected: []) == .joined(Self.vm))
        #expect(ViewedMachine.match(name: "studio.local", machineID: nil, joined: [Self.studio], connected: []) == .joined(Self.studio))
        #expect(ViewedMachine.match(name: "cloud box", machineID: nil, joined: [], connected: connected) == .connected("cloud-9"))
    }

    @Test func nothingIsGuessed() {
        let twin = JoinedMachine(id: "machine_s2", name: "Studio", state: .online)
        #expect(ViewedMachine.match(name: "Studio", machineID: nil, joined: [Self.studio, twin], connected: []) == .unknown)
        #expect(ViewedMachine.match(name: "Nope", machineID: "machine_zz", joined: [Self.studio], connected: connected) == .unknown)
        let revoked = JoinedMachine(id: "machine_s1", name: "Studio", state: .revoked)
        #expect(ViewedMachine.match(name: "Studio", machineID: "machine_s1", joined: [revoked], connected: []) == .unknown)
    }
}

/// Run Command's line: trimmed, and a blank one runs nothing.
struct MacScreenRunCommandLineTests {
    @Test func aLineIsTrimmedAndBlankIsNothing() {
        #expect(MacScreenRemoteTerminalMenu.cleaned("  uname -a \n") == "uname -a")
        #expect(MacScreenRemoteTerminalMenu.cleaned(" \n\t") == nil)
    }
}
