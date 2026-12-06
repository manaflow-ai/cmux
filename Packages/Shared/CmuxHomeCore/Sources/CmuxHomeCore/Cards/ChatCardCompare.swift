import Foundation

/// A compare card: labeled pictures side by side (Before and After, or variants A, B, C), one row per look
/// (Light, Dark, a size). A click on a picture opens it large; two columns compare side by side, flipped or
/// with a slider.
public struct ChatCardCompare: Sendable, Hashable {
    /// One look: its label and one picture per column.
    public struct Row: Sendable, Hashable {
        /// The row's label ("Light").
        public var label: String
        /// One source per column: an absolute path, a `file:` URL or an `https` URL.
        public var shots: [String]

        /// A row labeled `label` with `shots`.
        public init(label: String, shots: [String]) {
            self.label = label
            self.shots = shots
        }
    }

    /// The card's heading, if any.
    public var title: String?
    /// The columns' names, 2 to 4 ("Before", "After").
    public var columns: [String]
    /// The rows, 1 to 6.
    public var rows: [Row]

    /// A card of `columns` x `rows`.
    public init(title: String? = nil, columns: [String], rows: [Row]) {
        self.title = title
        self.columns = columns
        self.rows = rows
    }

    /// The pictures as a Markdown table whose empty corner, column names and row labels make it a
    /// before-and-after table (each picture's alt is "Row · Column"), under the title in bold.
    public var markdown: String {
        func cell(_ text: String) -> String { text.replacingOccurrences(of: "|", with: "\\|") }
        var lines: [String] = []
        if let title { lines += ["**\(title)**", ""] }
        lines.append("| | " + columns.map(cell).joined(separator: " | ") + " |")
        lines.append("|" + Array(repeating: "---|", count: columns.count + 1).joined())
        for row in rows {
            let shots = zip(columns, row.shots).map { column, shot in "![\(cell(row.label)) · \(cell(column))](\(shot))" }
            lines.append("| \(cell(row.label)) | " + shots.joined(separator: " | ") + " |")
        }
        return lines.joined(separator: "\n")
    }

    /// Whether `source` names a picture a card may show: an absolute path, a `file:` URL or an `https` URL,
    /// with no space or parenthesis (it goes into Markdown as written).
    static func isSource(_ source: String) -> Bool {
        guard !source.contains(where: { $0.isWhitespace || $0 == "(" || $0 == ")" }) else { return false }
        if source.hasPrefix("/") { return true }
        let lower = source.lowercased()
        return lower.hasPrefix("file:///") || (lower.hasPrefix("https://") && URL(string: source)?.host()?.isEmpty == false)
    }

    static func read(_ fields: ChatCardFields) -> Result<ChatCardCompare, ChatCardRefusal> {
        do throws(ChatCardRefusal) {
            let title = try fields.line("title", max: 80)
            guard let rawColumns = fields.object["columns"] as? [Any], (2...4).contains(rawColumns.count) else {
                return .failure(.field("columns"))
            }
            let columns = rawColumns.compactMap { ChatCardFields.line($0, max: 40) }
            guard columns.count == rawColumns.count else { return .failure(.field("columns")) }
            guard let rawRows = fields.object["rows"] as? [Any], (1...6).contains(rawRows.count) else { return .failure(.field("rows")) }
            var rows: [Row] = []
            for raw in rawRows {
                guard let row = raw as? [String: Any], let label = row["label"].flatMap({ ChatCardFields.line($0, max: 40) }),
                      let shots = row["shots"] as? [Any], shots.count == columns.count else { return .failure(.field("rows")) }
                let sources = shots.compactMap { $0 as? String }
                guard sources.count == shots.count, sources.allSatisfy({ isSource($0) && $0.count <= 2048 }) else {
                    return .failure(.field("shots"))
                }
                rows.append(Row(label: label, shots: sources))
            }
            return .success(ChatCardCompare(title: title, columns: columns, rows: rows))
        } catch {
            return .failure(error)
        }
    }
}
