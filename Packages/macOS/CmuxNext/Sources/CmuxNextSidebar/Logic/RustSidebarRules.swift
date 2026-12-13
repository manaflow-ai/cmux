/// The `sidebar_rules` op of `cmux_layout_reducer_json` (cmux-layout-reducer sidebar_rules.rs): the group join hold,
/// the connection label hold, the launch seed's merge plan and the pending folds. Swift keeps the timers, tasks,
/// observation and the section values; each call sends its state and gets the next state and the answer back.
/// Field names are the Rust structs' (snake_case). A refused call answers nil; the callers then change nothing.
/// `JoinNode`: `{"kind":"workspace","id":…}`, `{"kind":"group","members":[…]}` or `{"kind":"item"}`. `SeedEntry`:
/// `{"live": index}` or `{"saved": section id}`. `GroupFold`: a `(group, collapsed)` pair, a two-element JSON array.
/// `Request`: `rule` names it, the other fields are its arguments (nil ones are left out). `Reply`: every reply's
/// fields, each rule fills its own; `fold_apply` answers `writes` as pairs, `fold_echo` as objects.
nonisolated enum RustSidebarRules {
    struct JoinEntry: Codable, Equatable, Sendable { var group: String; var joined = false }
    struct JoinNode: Encodable { var kind: String; var id: String?; var members: [String]? }
    struct Due: Decodable { var id: String; var group: String }
    struct SeedMachine: Encodable, Equatable { var id: String; var local: Bool; var status: String; var needs_attention: Bool }
    struct SeedSection: Encodable, Equatable { var id: String; var machine: SeedMachine?; var has_workspaces: Bool }
    struct SeedState: Codable, Equatable, Sendable {
        var saved: [String] = []; var settled = false; var suppressed: [String] = []; var launch_order: [String] = []
    }
    struct SeedStep: Decodable { var reset_grace: Bool; var fill: String }
    struct SeedEntry: Decodable { var live: Int?; var saved: String? }
    struct SeedPlan: Decodable { var state: SeedState; var settle_now: Bool; var steps: [SeedStep]; var order: [SeedEntry]; var keep_listed: Bool }
    struct Fold: Codable, Equatable, Sendable { var collapsed: Bool; var serial: Int; var until_shown = false }
    struct Folds: Codable, Equatable, Sendable { var folds: [String: Fold] = [:]; var serial = 0 }
    struct FoldWrite: Decodable { var group: String; var collapsed: Bool; var set_model: Bool; var confirmed: Bool }
    struct GroupFold: Codable {
        var group: String; var collapsed: Bool
        init(_ group: String, _ collapsed: Bool) {
            self.group = group
            self.collapsed = collapsed
        }
        init(from decoder: any Decoder) throws {
            var pair = try decoder.unkeyedContainer()
            group = try pair.decode(String.self)
            collapsed = try pair.decode(Bool.self)
        }
        func encode(to encoder: any Encoder) throws {
            var pair = encoder.unkeyedContainer()
            try pair.encode(group)
            try pair.encode(collapsed)
        }
    }
    struct Request: Encodable {
        var rule: String, held: [String: JoinEntry]?, nodes: [JoinNode]?, catching_up: Bool?, id: String?, statuses: [String?]?, quiet_resume: Bool?
        var state: SeedState?, live: [SeedSection]?, launching: Bool?, failed: [String]?, unloaded: [String]?
        var folds: Folds?, group: String?, collapsed: Bool?, until_shown: Bool?, serial: Int?, shown: [String: Bool]?, last: [GroupFold]?
        var rows: [LeadRow]?, lead: SidebarLaunchLead?, awaits_document: Bool?, has_document: Bool?, has_blocks: Bool?
        init(_ rule: String) { self.rule = rule }
    }
    struct LeadRow: Encodable { var kind: String; var id: String; var y: Double; var height: Double }
    struct LeadReply: Decodable { var lead: SidebarLaunchLead?; var shown: SidebarLaunchLead?; var spent: Bool? }
    struct Reply: Decodable {
        var held: [String: JoinEntry]?, hidden: [String]?, due: [Due]?, claimed: Bool?, verdicts: [String]?
        var folds: Folds?, serial: Int?, holds: Bool?, dropped: Bool?, writes: [Write]?
        enum Write: Decodable {
            case pair(GroupFold), echo(FoldWrite)
            init(from decoder: any Decoder) throws {
                if let echo = try? FoldWrite(from: decoder) {
                    self = .echo(echo)
                } else {
                    self = .pair(try GroupFold(from: decoder))
                }
            }
        }
    }
    static func call(_ request: Request) -> Reply? { RustSidebarClient.call("sidebar_rules", request, as: Reply.self) }
    static func seed(_ request: Request) -> SeedPlan? { RustSidebarClient.call("sidebar_rules", request, as: SeedPlan.self) }
    /// A section's id on the wire: one string per `SectionID`, never two sections alike.
    static func key(_ id: SectionID) -> String {
        switch id {
        case .pinned: "pinned"
        case let .machine(machine): "machine:" + machine.rawValue
        case let .custom(custom): "custom:" + custom
        }
    }
}
