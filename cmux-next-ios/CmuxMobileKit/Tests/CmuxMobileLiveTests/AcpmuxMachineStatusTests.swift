import CmuxMobileAgentChat
@testable import CmuxMobileLive
import CmuxMobileModel
import Foundation
import Testing

@MainActor
@Suite struct AcpmuxMachineStatusTests {
    @Test func parsesPeerStatusAndHealthFromAcpmuxStatus() throws {
        let reply: JSONValue = .object([
            "device": .string("Studio"),
            "peers": .array([
                .object([
                    "name": .string("atlas-box"),
                    "transport": .string("wss://relay"),
                    "connected": .bool(true),
                    "cloudRegistryId": .string("vm-123"),
                    "state": .string("connected"),
                    "health": .object([
                        "load": .array([.number(0.8)]),
                        "cpus": .number(4),
                        "ram": .object(["freeBytes": .number(8_589_934_592), "totalBytes": .number(17_179_869_184)]),
                        "disk": .object(["freeBytes": .number(34_359_738_368), "totalBytes": .number(68_719_476_736)]),
                    ]),
                ]),
                .object([
                    "name": .string("ssh-build"),
                    "connected": .bool(false),
                    "state": .string("reconnecting"),
                ]),
            ]),
        ])
        let parsed = AcpmuxStatusReply(json: reply)
        #expect(parsed.device == "Studio")
        let atlas = try #require(parsed.peer(named: "ATLAS-BOX"))
        #expect(atlas.cloudRegistryID == "vm-123")
        #expect(atlas.connected)
        #expect(atlas.health?.load1 == 0.8)
        #expect(atlas.health?.cores == 4)
        #expect(atlas.health?.diskFreeBytes == 34_359_738_368)

        let ssh = try #require(parsed.peer(named: "ssh-build"))
        #expect(!ssh.connected)
        #expect(ssh.health == nil)
    }

    @Test func matchesCloudMachinesByIDThenUniqueName() {
        let vm1 = AgentCloudMachineInfo(id: "vm-1", name: "atlas-box", status: .running)
        let vmDupA = AgentCloudMachineInfo(id: "vm-2", name: "shared", status: .paused)
        let vmDupB = AgentCloudMachineInfo(id: "vm-3", name: "Shared", status: .running)
        let list = [vm1, vmDupA, vmDupB]

        #expect(matchedCloudMachine(from: list, cloudID: "vm-2", peerName: "Shared") == vmDupA)
        #expect(matchedCloudMachine(from: list, cloudID: nil, peerName: "ATLAS-BOX") == vm1)
        // Ambiguous name returns nil rather than picking the wrong Cloud VM.
        #expect(matchedCloudMachine(from: list, cloudID: nil, peerName: "shared") == nil)
    }

    @Test func resolvesPeerCloudLocalAndCloudRelayStates() throws {
        let cloudInfo = AgentCloudMachineInfo(
            id: "vm-atlas",
            name: "atlas-box",
            status: .running,
            size: AgentCloudMachineSpec(cpu: 4, memoryMB: 16_384, diskMB: 65_536)
        )
        let peerSession = try #require(AcpmuxSession(.object([
            "id": .string("s-peer"),
            "harness": .string("claude"),
            "cwd": .string("~/repo"),
            "peer": .string("atlas-box"),
            "status": .string("idle"),
        ])))
        let statusReply = AcpmuxStatusReply(
            device: "Studio",
            peers: [
                "atlas-box": AcpmuxPeerStatus(
                    name: "atlas-box",
                    connected: true,
                    cloudRegistryID: "vm-atlas",
                    health: AgentMachineResources(ramFreeGB: 12.9, load1: 0.4, cores: 4)
                )
            ]
        )
        let summary = AgentSessionSummary(
            id: "s-peer", name: "Task", harness: "claude", agentName: "Claude",
            cwd: "~/repo", workspaceTitle: "repo", macName: "Studio"
        )
        let resolvedPeer = resolveAcpmuxMachineState(
            session: peerSession,
            attachDetail: nil,
            summary: summary,
            cloudContext: nil,
            statusReply: statusReply,
            cloudMachines: [cloudInfo],
            isOffline: false
        )
        #expect(resolvedPeer?.kind == .cloud)
        #expect(resolvedPeer?.cloudMachine == cloudInfo)
        #expect(resolvedPeer?.resources?.load1 == 0.4)
        #expect(resolvedPeer?.resolvedChipState() == .ready)

        // Direct CloudChatRelay session keeps `.cloud` even though `session.peer == nil`.
        let directCloudSession = try #require(AcpmuxSession(.object([
            "id": .string("s-cloud"),
            "harness": .string("codex"),
            "cwd": .string("~/app"),
            "status": .string("idle"),
        ])))
        let pausedCloud = AgentCloudMachineInfo(id: "vm-atlas", name: "atlas-box", status: .paused)
        let resolvedDirect = resolveAcpmuxMachineState(
            session: directCloudSession,
            attachDetail: nil,
            summary: summary,
            cloudContext: pausedCloud,
            statusReply: AcpmuxStatusReply(),
            cloudMachines: [pausedCloud],
            isOffline: false
        )
        #expect(resolvedDirect?.kind == .cloud)
        #expect(resolvedDirect?.resolvedChipState() == .paused)

        // Local Mac session falls back cleanly to `.local`.
        let localOffline = resolveAcpmuxMachineState(
            session: directCloudSession,
            attachDetail: nil,
            summary: summary,
            cloudContext: nil,
            statusReply: statusReply,
            cloudMachines: [],
            isOffline: true
        )
        #expect(localOffline?.kind == .local)
        #expect(localOffline?.displayName == "Studio")
        #expect(localOffline?.resolvedChipState(isOffline: true) == .reconnecting)
    }

    @Test func sessionParsesHostAndHostKind() throws {
        let json: JSONValue = .object([
            "id": .string("s-1"),
            "harness": .string("claude"),
            "cwd": .string("~/cmux"),
            "host": .string("gpu-box"),
            "hostKind": .string("cloud"),
            "peer": .string("gpu-box"),
            "status": .string("idle"),
        ])
        let session = try #require(AcpmuxSession(json))
        #expect(session.host == "gpu-box")
        #expect(session.hostKind == "cloud")
        #expect(session.peer == "gpu-box")
    }
}
