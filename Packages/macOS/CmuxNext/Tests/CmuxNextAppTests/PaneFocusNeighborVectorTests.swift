import CmuxNextLayout
import CoreGraphics
import Foundation
import Testing

/// Replays schemas/pane-focus-neighbor/vectors.json (the answers the Swift
/// `FocusNavigation.neighbor` gave before it called Rust) through
/// `FocusNavigation`, which now sends its rows to `layout_pane_neighbor`.
/// cmux-layout-reducer-ffi's own test replays the same file at the op; this
/// proves the Swift side builds the rows and maps the answer back the same way.
struct PaneFocusNeighborVectorTests {
    struct Case: Decodable {
        var frames: [String: [Double]]
        var recency: [String]
        var columns: [[String]]
        var moves: [[String?]]
    }

    struct Vectors: Decodable {
        var cases: [Case]
    }

    static func vectors() throws -> Vectors {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { url.deleteLastPathComponent() }
        let file = url.appending(path: "schemas/pane-focus-neighbor/vectors.json")
        return try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: file))
    }

    static func direction(_ name: String) -> LayoutDirection? {
        switch name {
        case "left": .left
        case "right": .right
        case "up": .up
        case "down": .down
        default: nil
        }
    }

    @Test func everyMoveMatchesTheSwiftRule() throws {
        let vectors = try Self.vectors()
        #expect(!vectors.cases.isEmpty)
        var checked = 0
        for item in vectors.cases {
            var frames: [PaneID: CGRect] = [:]
            for (id, rect) in item.frames where rect.count == 4 {
                frames[PaneID(id)] = CGRect(x: rect[0], y: rect[1], width: rect[2], height: rect[3])
            }
            let recency = item.recency.map { PaneID($0) }
            let columns = item.columns.map { $0.map { PaneID($0) } }
            for move in item.moves where move.count == 3 {
                guard let from = move[0], let name = move[1], let direction = Self.direction(name) else { continue }
                let got = FocusNavigation.neighbor(of: PaneID(from), direction: direction, frames: frames,
                                                   recency: recency, columns: columns)
                #expect(got?.rawValue == move[2], "\(from) \(name)")
                checked += 1
            }
        }
        #expect(checked > 0)
    }
}
