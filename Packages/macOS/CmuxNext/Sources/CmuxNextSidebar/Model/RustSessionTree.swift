import Foundation

/// The `sidebar_session_tree` op of `cmux_layout_reducer_json` (cmux-layout-reducer sidebar_session_tree.rs): which
/// pull request pages a card may open and their `owner/repo`. Field names are the Rust request's. A refused call answers nil.
nonisolated enum RustSessionTree {
    struct Request: Encodable { var op: String; var url: String; var enterpriseHost: String? }
    struct Reply: Decodable { var openable: Bool?; var repository: String? }

    static func call(_ request: Request) -> Reply? { RustSidebarClient.call("sidebar_session_tree", request, as: Reply.self) }
}
