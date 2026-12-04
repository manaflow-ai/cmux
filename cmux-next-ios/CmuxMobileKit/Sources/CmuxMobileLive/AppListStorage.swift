import CmuxConversationCore
import CmuxMobileChief
import CmuxMobileListKit

extension ListStorageReport {
    /// This app's list stores for Settings › Developer: the shared list cache's quotas, the Chief
    /// history database (256 MB) and the agent transcript cache (48 MB), each against its cap.
    @MainActor public static var app: ListStorageReport {
        let chief = ChiefSession.transcripts
        let agents = AgentTranscriptCache.standard
        return ListStorageReport(cache: .standard, saved: [
            SavedStore(store: .chiefHistory, capBytes: chief.byteLimit) { await chief.storedBytes() },
            SavedStore(store: .agentTranscripts, capBytes: agents.totalBytes) { await agents.storedBytes() },
        ])
    }
}
