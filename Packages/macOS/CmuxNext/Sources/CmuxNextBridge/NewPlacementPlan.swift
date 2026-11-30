@_implementationOnly import CCmuxLayoutReducerFFI
public import Foundation

/// Where New ▸ Kind ▸ Placement opens its item and how it is made, asked of the layout reducer
/// (`new_placement` of `cmux_layout_reducer_json`, cmux-layout-reducer new_placement.rs, with its
/// tests). The app reads the facts (the pane's daemon) and runs the plan; the rule stays in Rust.
public nonisolated struct NewPlacementPlan: Equatable, Sendable {
    /// The layout op the placement asks for.
    public enum Op: Equatable, Sendable {
        /// A new split of the pane on `edge` (`right`, `left`, `top`, `bottom`).
        case split(edge: String)
        /// A new strip column after the pane's column, or before it when `left`.
        case column(left: Bool)
        case row
        case tab
        case workspace
        case window
    }

    public var op: Op
    /// The kind's own create makes it there in one daemon commit; else it is made unselected in
    /// the pane and moved there in one daemon move.
    public var madeInPlace: Bool
    /// The kind's own create runs; else it is made here and moved (an automated browser outside a tab).
    public var ownCreate: Bool
    /// The tab made here is marked agent-driven before its first load (a browser from the CLI, MCP or a script).
    public var agentDriven: Bool

    public init(op: Op, madeInPlace: Bool, ownCreate: Bool? = nil, agentDriven: Bool = false) {
        self.op = op
        self.madeInPlace = madeInPlace
        self.ownCreate = ownCreate ?? madeInPlace
        self.agentDriven = agentDriven
    }

    /// The plan for `kind` (`terminal`, `browser`, `agentChat`, `newTabPage`) at `place` (a fork
    /// destination's raw value). `tabSplit`: the pane's daemon makes a chat in its split
    /// (`conversation-tab-split-v1`). Nil when the reducer does not answer (an app FFI from before
    /// the operation): the caller then makes the item and moves it, which reaches every place.
    /// `origin`: what started the run (`ActionOrigin`'s raw value); the reply says whether the kind's own create
    /// runs and whether the tab is marked agent-driven.
    public init?(kind: String, place: String, tabSplit: Bool, origin: String = "user") {
        struct Request: Encodable { var kind: String, placement: String, tabSplit: Bool, origin: String }
        struct Reply: Decodable { var op: String, edge: String?, left: Bool?, make: String, ownCreate: Bool, agentDriven: Bool }
        guard let data = try? JSONEncoder().encode(Request(kind: kind, placement: place, tabSplit: tabSplit, origin: origin)) else { return nil }
        var output = [UInt8](repeating: 0, count: 256), length = 0
        let code: Int32 = data.withUnsafeBytes { request in
            "new_placement".withCString { operation in
                output.withUnsafeMutableBytes { buffer in
                    cmux_layout_reducer_json(request.bindMemory(to: UInt8.self).baseAddress, data.count, operation,
                                             buffer.bindMemory(to: UInt8.self).baseAddress, buffer.count, &length)
                }
            }
        }
        guard code == CMUX_LAYOUT_REDUCER_OK, length <= output.count,
              let reply = try? JSONDecoder().decode(Reply.self, from: Data(output.prefix(length))) else { return nil }
        let op: Op
        switch reply.op {
        case "split": guard let edge = reply.edge else { return nil }; op = .split(edge: edge)
        case "column": op = .column(left: reply.left ?? false)
        case "row": op = .row
        case "tab": op = .tab
        case "workspace": op = .workspace
        case "window": op = .window
        default: return nil
        }
        self.init(op: op, madeInPlace: reply.make == "in_place", ownCreate: reply.ownCreate, agentDriven: reply.agentDriven)
    }

    /// The op of `place` alone, made then moved: what runs when the reducer does not answer. `agentDriven`
    /// is the caller's (a tab, the only one made in place, keeps its own create either way).
    public static func fallback(place: String, agentDriven: Bool = false) -> NewPlacementPlan? {
        let op: Op? = switch place {
        case "right": .split(edge: "right")
        case "left": .split(edge: "left")
        case "up": .split(edge: "top")
        case "down": .split(edge: "bottom")
        case "columnRight": .column(left: false)
        case "columnLeft": .column(left: true)
        case "row": .row
        case "tab": .tab
        case "workspace": .workspace
        case "window": .window
        default: nil
        }
        return op.map { NewPlacementPlan(op: $0, madeInPlace: $0 == .tab, agentDriven: agentDriven) }
    }
}


extension NewPlacementPlan {
    /// Rust chooses the missing split frames and restores the single renderer's Cmd-T size last.
    public static func newTabPrefetch(parked: CGSize, splits: [CGSize], cached: [CGSize]) -> [CGSize] {
        struct Size: Codable {
            var width: Double, height: Double
            init(_ size: CGSize) { width = size.width; height = size.height }
            var size: CGSize { CGSize(width: width, height: height) }
        }
        struct Request: Encodable { var parked: Size, splits: [Size], cached: [Size] }
        guard let data = try? JSONEncoder().encode(Request(parked: Size(parked), splits: splits.map(Size.init), cached: cached.map(Size.init))) else { return [] }
        var output = [UInt8](repeating: 0, count: 1024), length = 0
        let code: Int32 = data.withUnsafeBytes { request in
            "new_tab_prefetch".withCString { operation in
                output.withUnsafeMutableBytes { buffer in
                    cmux_layout_reducer_json(request.bindMemory(to: UInt8.self).baseAddress, data.count, operation,
                                             buffer.bindMemory(to: UInt8.self).baseAddress, buffer.count, &length)
                }
            }
        }
        guard code == CMUX_LAYOUT_REDUCER_OK, length <= output.count,
              let sizes = try? JSONDecoder().decode([Size].self, from: Data(output.prefix(length))) else { return [] }
        return sizes.map(\.size)
    }
}
