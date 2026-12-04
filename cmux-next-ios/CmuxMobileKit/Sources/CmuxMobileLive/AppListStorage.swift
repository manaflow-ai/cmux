import CmuxConversationCore
import CmuxMobileChief
import CmuxMobileListKit

extension ListStorageReport {
    /// This app's list stores for Settings › Developer: the shared list cache's quotas, the Chief
    /// history database (256 MB) and the agent transcript cache (48 MB), each against its cap.
    @MainActor public static var app: ListStorageReport {
        let chief = ChiefSession.transcripts
        let chiefFolder = chief.directory
        let agents = AgentTranscriptCache.standard
        return ListStorageReport(cache: .standard, saved: [
            // Its files on disk, not only the pages the cap counts: the write-ahead log and pages
            // waiting to be freed show too, so the row never reads smaller than the disk it takes.
            SavedStore(store: .chiefHistory, capBytes: chief.byteLimit) { ListStorageReport.directoryBytes(chiefFolder) },
            SavedStore(store: .agentTranscripts, capBytes: agents.totalBytes) { await agents.storedBytes() },
        ])
    }
}
