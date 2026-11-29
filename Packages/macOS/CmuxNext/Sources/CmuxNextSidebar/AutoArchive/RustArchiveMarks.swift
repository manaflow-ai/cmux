import Foundation

/// The `sidebar_archive_marks` op of `cmux_layout_reducer_json` (cmux-layout-reducer sidebar_archive_marks.rs): what
/// auto-archive and the bulk archive rows read off the document's records (archived, pinned, the groups above an item).
/// Field names are the Rust structs'. A refused call answers nil.
nonisolated enum RustArchiveMarks {
    struct Record: Encodable { var section: String; var parent: String?; var archived: Bool; var pinned_in_group: Bool; var group: Bool }
    struct Candidate: Encodable {
        var item: String, workspace: String, shown: Bool, archived: Bool, pinned: Bool
        init(_ candidate: AutoArchivePlanner.Candidate) {
            (item, workspace, shown, archived, pinned) = (candidate.item, candidate.workspace, candidate.shown, candidate.archived, candidate.pinned)
        }
    }
    struct Used: Encodable { var item: String; var last_active: Double?; var seen: Double? }
    struct Request: Encodable {
        var op: String, records: [String: Record], items: [String?]?, candidates: [Candidate]?, shown: [String]?, used: [Used]?
        init(_ op: String, _ records: SidebarDocRecords) {
            self.op = op
            self.records = records.items.mapValues {
                Record(section: $0.section, parent: $0.parent, archived: $0.archived, pinned_in_group: $0.pinnedInGroup, group: $0.body.isGroup)
            }
        }
        enum CodingKeys: String, CodingKey { case op, records, items, shown, candidates = "candidates", used = "candidates_used" }
    }
    struct Marked: Decodable { var shown: Bool; var archived: Bool; var pinned: Bool; var groups: [String] }
    struct Row: Decodable { var index: Int; var last_active: Double? }
    struct Reply: Decodable { var archivable: [String]?; var marks: [Marked]?; var rows: [Row]? }

    static func call(_ request: Request) -> Reply? { RustSidebarClient.call("sidebar_archive_marks", request, as: Reply.self) }
}
