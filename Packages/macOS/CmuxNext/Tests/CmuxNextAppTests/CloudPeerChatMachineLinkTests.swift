@testable import CmuxNextApp
import Foundation
import Testing

/// A Cloud chat started from New Tab sits in a workspace of this Mac and reaches its machine through this Mac's
/// acpmux (the session's lane `peer` is the machine's title). Its pane got no machine link, so the page never read
/// the machine as paused: typing and focus never woke it, and a send went to acpmux and was refused instead of
/// queueing under "Waking the machine…" (the person: "can't resume/follow up in a Cloud chat whose machine paused").
/// This Mac's acpmux lists a peer's sessions only while the peer is up, so the machine is remembered for the sleep.
@MainActor
struct CloudPeerChatMachineLinkTests {
    private let clouds = ["cloud-chats-17": "vm_sleepy"]

    private func machine(remote: String? = nil, session: String?, peers: [String: String], memory: CloudChatMachineMemory) -> String? {
        SidebarBridge.paneMachine(remote: remote, session: session, peer: { peers[$0] }, cloudMachine: { clouds[$0] },
                                  remembered: { memory.machine(of: $0) }, remember: { memory.remember(session: $0, machine: $1) })
    }

    private func memory() -> CloudChatMachineMemory {
        CloudChatMachineMemory(defaults: UserDefaults(suiteName: "CloudPeerChatMachineLinkTests.\(UUID().uuidString)")!)
    }

    @Test func aPausedCloudChatOnThisMacsAcpmuxKeepsItsMachinesLink() {
        let memory = memory()
        // Up: the lane names the peer.
        #expect(machine(session: "chat-1", peers: ["chat-1": "cloud-chats-17"], memory: memory) == "vm_sleepy")
        // Paused: acpmux lists no session of that peer, the machine is still the chat's.
        #expect(machine(session: "chat-1", peers: [:], memory: memory) == "vm_sleepy")
    }

    @Test func theMachineIsKeptAcrossARelaunch() {
        let suite = "CloudPeerChatMachineLinkTests.\(UUID().uuidString)"
        CloudChatMachineMemory(defaults: UserDefaults(suiteName: suite)!).remember(session: "chat-1", machine: "vm_sleepy")
        #expect(CloudChatMachineMemory(defaults: UserDefaults(suiteName: suite)!).machine(of: "chat-1") == "vm_sleepy")
    }

    @Test func aTabOnARemoteDaemonKeepsThatDaemonsMachine() {
        #expect(machine(remote: "vm_daemon", session: "chat-1", peers: ["chat-1": "cloud-chats-17"], memory: memory()) == "vm_daemon")
    }

    @Test(arguments: [
        (session: String?.none, note: "a new chat has no session"),
        (session: "chat-local", note: "a chat on this Mac has no peer"),
        (session: "chat-ssh", note: "a peer that is no Cloud machine"),
    ])
    func noCloudMachineNoLink(session: String?, note: String) {
        #expect(machine(session: session, peers: ["chat-ssh": "studio"], memory: memory()) == nil, "\(note)")
    }

    @Test func theMemoryKeepsTheNewestChats() {
        let memory = memory()
        for index in 0...CloudChatMachineMemory.limit { memory.remember(session: "chat-\(index)", machine: "vm_\(index)") }
        #expect(memory.machine(of: "chat-0") == nil)
        #expect(memory.machine(of: "chat-\(CloudChatMachineMemory.limit)") == "vm_\(CloudChatMachineMemory.limit)")
    }
}
