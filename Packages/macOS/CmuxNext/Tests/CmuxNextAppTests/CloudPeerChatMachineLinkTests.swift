@testable import CmuxNextApp
import Testing

/// A Cloud chat started from New Tab sits in a workspace of this Mac and reaches its machine through this Mac's
/// acpmux (the session's lane `peer` is the machine's title). Its pane got no machine link, so the page never read
/// the machine as paused: typing and focus never woke it, and a send went to acpmux and was refused instead of
/// queueing under "Waking the machine…" (the person: "can't resume/follow up in a Cloud chat whose machine paused").
@MainActor
struct CloudPeerChatMachineLinkTests {
    private let peers = ["chat-1": "cloud-chats-17"]
    private let clouds = ["cloud-chats-17": "vm_sleepy"]

    @Test func aCloudChatOnThisMacsAcpmuxGetsItsMachinesLink() {
        let machine = SidebarBridge.paneMachine(remote: nil, session: "chat-1", peer: { peers[$0] }, cloudMachine: { clouds[$0] })
        #expect(machine == "vm_sleepy")
    }

    @Test func aTabOnARemoteDaemonKeepsThatDaemonsMachine() {
        let machine = SidebarBridge.paneMachine(remote: "vm_daemon", session: "chat-1", peer: { peers[$0] }, cloudMachine: { clouds[$0] })
        #expect(machine == "vm_daemon")
    }

    @Test(arguments: [
        (session: String?.none, note: "a new chat has no session"),
        (session: "chat-local", note: "a chat on this Mac has no peer"),
        (session: "chat-ssh", note: "a peer that is no Cloud machine"),
    ])
    func noCloudMachineNoLink(session: String?, note: String) {
        let peers = ["chat-ssh": "studio"]
        #expect(SidebarBridge.paneMachine(remote: nil, session: session, peer: { peers[$0] }, cloudMachine: { clouds[$0] }) == nil, "\(note)")
    }
}
