// DEBUG and Demo builds only, as the agent chat gallery is.
#if DEBUG && os(iOS)
import CmuxMobileAgentChat
import Foundation

/// The agent chat gallery's scenarios built from raw acpmux records go through the live chat's own
/// mapping (``AcpmuxRecords``), so their frames show what a real chat draws for those records, not a
/// hand-made event list: a scenario's `records` (``install()``), and the Mac's display-plan
/// transcripts (``events(_:)``, `AgentChatGalleryRoot(records:)`).
public enum AcpmuxGalleryRecords {
    @MainActor public static func install() {
        let records = AcpmuxRecords(sessionID: "gallery")
        AgentChatGalleryRoot.recordMapper = { records.map($0) }
    }

    /// acpmux record lines (one JSON record a line, as `_acpmux/events` sends them and the Mac's
    /// display-plan fixtures hold them) as chat events.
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
