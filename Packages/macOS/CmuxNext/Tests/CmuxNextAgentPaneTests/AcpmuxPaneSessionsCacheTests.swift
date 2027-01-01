@testable import CmuxNextAgentPane
import Testing

struct AcpmuxPaneSessionsCacheTests {
    @Test func recapCacheUsesFifoEvictionAndNilRemovalWithoutWipingHotEntries() {
        let sessions = AcpmuxPaneSessions(maxCachedSessions: 3)
        sessions.setRecap("on", of: "s1")
        sessions.setRecap("off", of: "s2")
        sessions.setRecap("default", of: "s3")
        #expect(sessions.recap(of: "s1") == "on")

        // Updating an existing session keeps all 3 cached entries.
        sessions.setRecap("off", of: "s1")
        #expect(sessions.recap(of: "s1") == "off")
        #expect(sessions.recap(of: "s2") == "off")
        #expect(sessions.recap(of: "s3") == "default")

        // Adding a 4th session evicts only the oldest (s1).
        sessions.setRecap("on", of: "s4")
        #expect(sessions.recap(of: "s1") == nil)
        #expect(sessions.recap(of: "s2") == "off")
        #expect(sessions.recap(of: "s3") == "default")
        #expect(sessions.recap(of: "s4") == "on")

        // Clearing an absent or present session with nil never wipes sibling entries.
        sessions.setRecap(nil, of: "missing")
        #expect(sessions.recap(of: "s2") == "off")
        #expect(sessions.recap(of: "s3") == "default")
        #expect(sessions.recap(of: "s4") == "on")

        sessions.setRecap(nil, of: "s2")
        #expect(sessions.recap(of: "s2") == nil)
        #expect(sessions.recap(of: "s3") == "default")
        #expect(sessions.recap(of: "s4") == "on")
    }

    @Test func folderAndHarnessCachesStayBoundedViaFifoEviction() {
        let sessions = AcpmuxPaneSessions(maxCachedSessions: 2)
        sessions.setFolder("/tmp/a", of: "s1")
        sessions.setFolder("/tmp/b", of: "s2")
        sessions.setFolder("/tmp/c", of: "s3")

        #expect(sessions.folder(of: "s1") == nil)
        #expect(sessions.folder(of: "s2") == "/tmp/b")
        #expect(sessions.folder(of: "s3") == "/tmp/c")

        for i in 1...3 {
            sessions.observeFolder(
                ["result": ["session": ["sessionId": "h\(i)", "harness": "claude"]]],
                replyTo: "_acpmux/attach"
            )
        }
        #expect(sessions.harness(of: "h1") == nil)
        #expect(sessions.harness(of: "h2") == "claude")
        #expect(sessions.harness(of: "h3") == "claude")
    }
}
