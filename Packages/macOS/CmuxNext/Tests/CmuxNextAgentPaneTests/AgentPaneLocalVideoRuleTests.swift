@testable import CmuxNextAgentPane
import CmuxEgress
import Testing

/// Lawrence, 2026-12-05: "like if the agent sends me a video". The agent pane's host decides which local video a reply
/// may play (its folders, /tmp and home, never a credentials folder) by the same rule the Chief pane uses: CmuxEgress
/// `WebMedia` (schemas/web-media/policy.json `local`). A change to one copy alone fails here.
struct AgentPaneLocalVideoRuleTests {
    @Test func theHostReadsLocalVideosByTheSharedRule() {
        #expect(AgentPaneReplyPaths.videoExtensions == WebMedia.localVideoExtensions)
        #expect(AgentPaneReplyPaths.deniedFolders == WebMedia.deniedFolders)
        for name in [".env", ".env.local", "id.pem", "server.key", "clip.mp4", "notes.txt"] {
            #expect(AgentPaneReplyPaths.isDeniedName(name) == WebMedia.isDeniedName(name), "\(name)")
        }
    }
}
