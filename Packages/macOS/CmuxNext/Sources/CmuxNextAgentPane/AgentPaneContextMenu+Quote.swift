import Foundation

extension AgentPaneContextMenu {
    /// `text` as a Markdown quote, with a blank line after it for the reply.
    nonisolated static func quote(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.utf8.count + 16)
        var start = text.startIndex
        var done = false
        while !done {
            let nl = text[start..<text.endIndex].firstIndex(of: "\n")
            out.append("> ")
            out.append(contentsOf: text[start..<(nl ?? text.endIndex)])
            if let nl {
                out.append("\n")
                start = text.index(after: nl)
            } else {
                done = true
            }
        }
        out.append("\n\n")
        return out
    }
}
