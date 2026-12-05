// DEBUG builds only: the agent chat gallery's replay of recorded transcripts.
#if DEBUG
import CmuxMobileAgentChat
import Foundation

/// acpmux record lines (one JSON record a line, as `_acpmux/events` sends them and the Mac's
/// display-plan fixtures hold them) as chat events, through the live decoder (``AcpmuxRecords``):
/// the agent chat gallery replays the Mac's transcripts with it (`AgentChatGalleryRoot(records:)`).
public enum AcpmuxGalleryRecords {
    public static func events(_ lines: String) -> [AgentSessionEvent] {
        let records = AcpmuxRecords(sessionID: "gallery")
        let decoder = JSONDecoder()
        return lines.split(separator: "\n").flatMap { line -> [AgentSessionEvent] in
            guard let record = try? decoder.decode(JSONValue.self, from: Data(line.utf8)) else { return [] }
            return records.map(record)
        }
    }
}
#endif
