import CmuxMetalTranscript
import CmuxMetalTranscriptCore
import Foundation

/// A tool call's item and an edit card's flags, apart from the record mapping (``AgentPaneMetalRecords``).
nonisolated extension AgentPaneMetalRecords {
    /// An `Edited <file>` card's title from its fields (`Edited <file>`, `+N`, `-M`, flags, first hunk header, path;
    /// unit-separated, ``MacAgentPaneDiff``) with the reader's flags as the fourth: `f` the file folded to its row,
    /// `w` its lines wrapping. Empty trailing fields are dropped (a title never ends in a separator).
    func editTitle(_ fields: [String], id: String) -> String {
        var fields = fields + Array(repeating: "", count: max(0, 4 - fields.count))
        fields[3] = (opened.contains("file:" + id) ? "f" : "") + (opened.contains("wrapdiff:" + id) ? "w" : "")
        while fields.count > 3, fields.last?.isEmpty == true { fields.removeLast() }
        return fields.joined(separator: MacAgentPaneMarks.field)
    }

    /// A shell call's title with its flags: the reader's Wrap lines and whether its whole output is a table (an
    /// output line is laid out with only its own bytes, so the presenter cannot tell); any other title as it is.
    func shellTitle(_ item: TranscriptItem) -> String {
        MacAgentPaneMarks.shellTitle(item.title, flipped: opened.contains("wrap:" + item.id),
                                     table: !MacAgentPanePresenter.outputWraps(item.text))
    }

    static func toolItem(_ call: [String: Any], id: String) -> TranscriptItem {
        var title = call["title"] as? String ?? call["kind"] as? String ?? "Tool"
        // A read is labelled by the file it read (ToolRow.tsx: "Read /home/dev/cmux/screenshot.png").
        if call["kind"] as? String == "read",
           let path = ((call["locations"] as? [[String: Any]])?.first?["path"] as? String)
            ?? ((call["rawInput"] as? [String: Any])?["file_path"] as? String) {
            title = "Read " + path
        }
        let status: TranscriptItem.Status = switch call["status"] as? String {
        case "completed": .completed
        case "failed": .failed
        default: .running
        }
        // A shell call: its command for the opened Shell card and the pane's words for the row (CommandRow.tsx).
        if let shell = AgentPaneMetalCommandLabel.title(call, status: status) { title = shell }
        let content = call["content"] as? [[String: Any]] ?? []
        if let diff = content.first(where: { $0["type"] as? String == "diff" }) {
            return TranscriptItem(id: id, role: .assistant, kind: .diff, title: title, status: status,
                                  string: unifiedDiff(path: diff["path"] as? String ?? "",
                                                      old: diff["oldText"] as? String ?? "",
                                                      new: diff["newText"] as? String ?? ""))
        }
        // A call that returned a picture stays its row, with the picture as the row's chip (``MacAgentPanePresenter``).
        if let data = imageData(call) {
            return TranscriptItem(id: id, role: .assistant, kind: .tool, title: title, status: status,
                                  string: "", imageSize: imageSize(data))
        }
        var output = content.compactMap { block -> String? in
            ((block["content"] as? [String: Any])?["text"] as? String)
        }.joined(separator: "\n")
        if output.isEmpty, let raw = call["rawOutput"] as? [String: Any] {
            output = raw["stdout"] as? String ?? raw["output"] as? String ?? ""
        }
        return TranscriptItem(id: id, role: .assistant, kind: .tool, title: title, status: status, string: output)
    }

    static func imageData(_ call: [String: Any]) -> String? {
        for block in call["content"] as? [[String: Any]] ?? [] {
            if let inner = block["content"] as? [String: Any], inner["type"] as? String == "image",
               let data = inner["data"] as? String { return data }
        }
        return nil
    }

    /// The pixel size in a base64 PNG's IHDR (its first 24 bytes), else zero.
    static func imageSize(_ base64: String) -> CGSize {
        guard let head = Data(base64Encoded: String(base64.prefix(32))), head.count >= 24,
              head.starts(with: [0x89, 0x50, 0x4E, 0x47]) else { return .zero }
        let int = { (at: Int) in head[at..<at + 4].reduce(0) { $0 << 8 | Int($1) } }
        return CGSize(width: int(16), height: int(20))
    }
}
