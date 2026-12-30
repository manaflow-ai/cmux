public import Foundation

nonisolated extension AgentPaneSeed {
    /// The longest selection a tab-seeded draft carries, in characters.
    public static let selectionLimit = 8_000

    /// The page's selection, read in an isolated world (the DOM selection is shared, page globals are not).
    public static let selectionScript = "String(window.getSelection ? window.getSelection() : '')"

    /// A terminal's selection as a fenced block, or nil without one.
    public static func terminalDraft(selection: String?) -> String? {
        guard let text = trimmed(selection) else { return nil }
        var longestRun = 0
        var run = 0
        for scalar in text.unicodeScalars {
            if scalar == "`" {
                run += 1
                if run > longestRun { longestRun = run }
            } else {
                run = 0
            }
        }
        let fence = String(repeating: "`", count: max(3, longestRun + 1))
        return "\(fence)\n\(text)\n\(fence)\n\n"
    }

    /// A page's title and URL, then its selection quoted off the main thread, or nil for a blank tab.
    @concurrent
    public static func browserDraft(title: String?, url: URL?, selection: String?) async -> String? {
        let address = url.flatMap { ["http", "https", "file"].contains($0.scheme?.lowercased() ?? "") ? $0.absoluteString : nil }
        let heading = trimmed(title).flatMap { $0 == address ? nil : $0 }
        let quoted = trimmed(selection)
        guard heading != nil || address != nil || quoted != nil else { return nil }
        var out = ""
        if let heading { out.append(heading) }
        if let address {
            if !out.isEmpty { out.append("\n") }
            out.append(address)
        }
        if let quoted {
            if !out.isEmpty { out.append("\n\n") }
            var start = quoted.startIndex
            var done = false
            while !done {
                let nl = quoted[start..<quoted.endIndex].firstIndex(of: "\n")
                let line = quoted[start..<(nl ?? quoted.endIndex)]
                out.append(line.isEmpty ? ">" : "> ")
                out.append(contentsOf: line)
                if let nl {
                    out.append("\n")
                    start = quoted.index(after: nl)
                } else {
                    done = true
                }
            }
        }
        out.append("\n\n")
        return out
    }

    private static func trimmed(_ text: String?) -> String? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text.count > selectionLimit ? String(text.prefix(selectionLimit)) + "…" : text
    }
}
