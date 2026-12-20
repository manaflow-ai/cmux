import Foundation

/// The edit card's unified diff, apart from the record mapping (``AgentPaneMetalRecords``).
nonisolated extension AgentPaneMetalRecords {
    /// An ACP diff (`oldText`, `newText`) as unified hunks of a line diff (longest common subsequence, 3 lines of
    /// context), as the React pane counts and draws it. Past 4M line pairs: one hunk, the common head and tail as
    /// context and the middle removed then added.
    static func unifiedDiff(path: String, old: String, new: String) -> String {
        // A final newline ends the last line; it starts no empty one (React's card draws no blank last line).
        func lines(_ text: String) -> ArraySlice<Substring> {
            let all = text.split(separator: "\n", omittingEmptySubsequences: false)
            return text.hasSuffix("\n") ? all.dropLast() : all[...]
        }
        let a = Array(lines(old)), b = Array(lines(new))
        var head = 0
        while head < a.count, head < b.count, a[head] == b[head] { head += 1 }
        var tail = 0
        while tail < a.count - head, tail < b.count - head, a[a.count - 1 - tail] == b[b.count - 1 - tail] { tail += 1 }
        let midA = Array(a[head..<(a.count - tail)]), midB = Array(b[head..<(b.count - tail)])
        // Every line marked: " " kept, "-" removed, "+" added, with its old and new line numbers.
        var marked: [(mark: Character, text: Substring)] = a[..<head].map { (" ", $0) }
        if midA.count * midB.count <= 4_000_000 {
            let n = midA.count, m = midB.count
            var lcs = [Int32](repeating: 0, count: (n + 1) * (m + 1))
            if n > 0, m > 0 {
                for i in stride(from: n - 1, through: 0, by: -1) {
                    for j in stride(from: m - 1, through: 0, by: -1) {
                        lcs[i * (m + 1) + j] = midA[i] == midB[j] ? lcs[(i + 1) * (m + 1) + j + 1] + 1
                            : max(lcs[(i + 1) * (m + 1) + j], lcs[i * (m + 1) + j + 1])
                    }
                }
            }
            var i = 0, j = 0
            while i < n || j < m {
                if i < n, j < m, midA[i] == midB[j] { marked.append((" ", midA[i])); i += 1; j += 1 }
                // On a tie the removal comes first, so a replaced run reads removed then added, as git and the
                // React pane order it.
                else if i < n, j == m || lcs[(i + 1) * (m + 1) + j] >= lcs[i * (m + 1) + j + 1] { marked.append(("-", midA[i])); i += 1 }
                else { marked.append(("+", midB[j])); j += 1 }
            }
        } else {
            marked += midA.map { ("-", $0) } + midB.map { ("+", $0) }
        }
        marked += a[(a.count - tail)...].map { (" ", $0) }
        var lines = ["--- a/\(path)", "+++ b/\(path)"]
        let changed = marked.indices.filter { marked[$0].mark != " " }
        var k = 0
        while k < changed.count {
            // One hunk: changes no more than 6 kept lines apart, with 3 lines of context each side.
            var last = k
            while last + 1 < changed.count, changed[last + 1] - changed[last] <= 7 { last += 1 }
            let from = max(0, changed[k] - 3), to = min(marked.count, changed[last] + 4)
            let before = marked[..<from], span = marked[from..<to]
            let oldStart = before.filter { $0.mark != "+" }.count + 1, newStart = before.filter { $0.mark != "-" }.count + 1
            lines.append("@@ -\(oldStart),\(span.filter { $0.mark != "+" }.count) +\(newStart),\(span.filter { $0.mark != "-" }.count) @@")
            lines += span.map { "\($0.mark)\($0.text)" }
            k = last + 1
        }
        return lines.joined(separator: "\n")
    }
}
