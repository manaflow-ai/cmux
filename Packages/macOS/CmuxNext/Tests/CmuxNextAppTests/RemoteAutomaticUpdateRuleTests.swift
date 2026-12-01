import CmuxNextRemote
import Testing

    @Test func aMachineRunningAgentsAndPeerSessionsIsUpdated() {
        let busy = status(#""liveAgents":3,"remoteSessions":1,"personKey":false"#)
        #expect(busy.mayUpdateAutomatically(ownInstance: nil))
    }

    @Test func aMachineHoldingThisAppsOwnKeyIsUpdated() {
        let ours = status(#""liveAgents":1,"remoteSessions":0,"personKey":true,"personInstance":"mac-a""#)
        #expect(ours.mayUpdateAutomatically(ownInstance: "mac-a"))
    }

    @Test func aMachineHoldingAnotherClientsKeyIsLeftToThePerson() {
        let theirs = status(#""liveAgents":0,"remoteSessions":0,"personKey":true,"personInstance":"mac-b""#)
        #expect(!theirs.mayUpdateAutomatically(ownInstance: "mac-a"))
    }

}

}
