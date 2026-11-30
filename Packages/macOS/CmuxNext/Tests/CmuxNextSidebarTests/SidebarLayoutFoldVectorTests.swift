@testable import CmuxNextSidebar
import Foundation
import Testing

/// Replays schemas/sidebar-layout-fold/vectors.json (the fold, insert, removal and excerpt splices) through the op the
/// Swift splices call (`sidebar_layout_fold`), and reads every reply layout's rows back through `SidebarLayoutWire`:
/// the rules are proved in cmux-layout-reducer's own replay of the same file; this proves the boundary both ways.
struct SidebarLayoutFoldVectorTests {
    static let rules: Set<String> = ["fold", "excerpt", "insert_loose", "remove_loose"]

    static func cases() throws -> [SidebarJSON] {
        // Tests/CmuxNextSidebarTests/<file> -> repository root.
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { url.deleteLastPathComponent() }
        let file = url.appending(path: "schemas/sidebar-layout-fold/vectors.json")
        let vectors = try JSONDecoder().decode(SidebarJSON.self, from: Data(contentsOf: file))
        guard case let .object(fields) = vectors, case let .array(cases) = fields["cases"] ?? .null else { return [] }
        return cases.filter { c in
            guard case let .object(o) = c, case let .object(request) = o["request"] ?? .null else { return false }
            return rules.contains(request["rule"]?.string ?? "")
        }
    }

    @Test func everySpliceVectorAnswersAsRecorded() throws {
        let cases = try Self.cases()
        #expect(cases.count >= 30)
        for c in cases {
            guard case let .object(o) = c, let request = o["request"], let expected = o["reply"] else { continue }
            let name = o["name"]?.string ?? "?"
            let reply = RustSidebarClient.call("sidebar_layout_fold", request, as: SidebarJSON.self)
            #expect(reply.map { Self.same($0, expected) } == true, "\(name)")
        }
    }

    @Test func everyReplyRowReadsBackAsSent() throws {
        for c in try Self.cases() {
            guard case let .object(o) = c, let reply = o["reply"], reply != .null, case let .object(l) = reply,
                  case let .array(raw) = l["rows"] ?? .null else { continue }
            let name = o["name"]?.string ?? "?"
            let rows = try #require(SidebarLayoutWire.readRows(reply) { _ in nil }, "\(name)")
            #expect(rows.count == raw.count, "\(name)")
            for (row, sent) in zip(rows, raw) {
                #expect(Self.same(SidebarLayoutWire.row(row), sent), "\(name): \(row.key)")
            }
        }
    }

    /// JSON equality with numbers compared as doubles and a missing field the same as null (serde skips none).
    static func same(_ a: SidebarJSON, _ b: SidebarJSON) -> Bool {
        switch (a, b) {
        case let (.number(x), .number(y)): return abs(x - y) < 0.000_1
        case let (.array(x), .array(y)): return x.count == y.count && zip(x, y).allSatisfy { same($0, $1) }
        case let (.object(x), .object(y)):
            return Set(x.keys).union(y.keys).allSatisfy { same(x[$0] ?? .null, y[$0] ?? .null) }
        default: return a == b
        }
    }
}
