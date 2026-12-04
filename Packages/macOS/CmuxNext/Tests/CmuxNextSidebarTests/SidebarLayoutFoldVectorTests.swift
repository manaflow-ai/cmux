@testable import CmuxNextSidebar
import Foundation
import Testing

/// Replays schemas/sidebar-layout-fold/vectors.json (the fold, insert, removal and excerpt splices) through the op the
/// Swift splices call (`sidebar_layout_fold`), and reads every reply layout back through `SidebarLayoutWire.Layout`:
/// the rules are proved in cmux-layout-reducer's own replay of the same file; this proves the boundary both ways.
struct SidebarLayoutFoldVectorTests {
    static let rules: Set<String> = ["fold", "excerpt", "insert_loose", "remove_loose"]

    static func cases() throws -> [[String: Any]] {
        // Tests/CmuxNextSidebarTests/<file> -> repository root.
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { url.deleteLastPathComponent() }
        let file = url.appending(path: "schemas/sidebar-layout-fold/vectors.json")
        let vectors = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any]
        let cases = vectors?["cases"] as? [[String: Any]] ?? []
        return cases.filter { rules.contains(($0["request"] as? [String: Any])?["rule"] as? String ?? "") }
    }

    static func json(_ data: Data?) -> Any? { data.flatMap { try? JSONSerialization.jsonObject(with: $0, options: .fragmentsAllowed) } }

    @Test func everySpliceVectorAnswersAsRecorded() throws {
        let cases = try Self.cases()
        #expect(cases.count >= 30)
        for c in cases {
            let name = c["name"] as? String ?? "?"
            let request = try JSONSerialization.data(withJSONObject: try #require(c["request"]))
            let reply = Self.json(RustSidebarClient.reply("sidebar_layout_fold", json: request))
            #expect(reply.map { Self.same($0, c["reply"] ?? NSNull()) } == true, "\(name)")
        }
    }

    @Test func everyReplyLayoutReadsBackAsSent() throws {
        for c in try Self.cases() {
            guard let reply = c["reply"] as? [String: Any], let raw = reply["rows"] as? [Any] else { continue }
            let name = c["name"] as? String ?? "?"
            let data = try JSONSerialization.data(withJSONObject: reply)
            let layout = try JSONDecoder().decode(SidebarLayoutWire.Layout.self, from: data)
            #expect(layout.sidebarRows { _ in nil }.count == raw.count, "\(name)")
            #expect(Self.same(try #require(Self.json(try JSONEncoder().encode(layout))), reply), "\(name)")
        }
    }

    /// JSON equality with numbers compared as doubles and a missing field the same as null (serde skips none).
    static func same(_ a: Any, _ b: Any) -> Bool {
        switch (a, b) {
        case let (x as [String: Any], y as [String: Any]):
            return Set(x.keys).union(y.keys).allSatisfy { same(x[$0] ?? NSNull(), y[$0] ?? NSNull()) }
        case let (x as [Any], y as [Any]): return x.count == y.count && zip(x, y).allSatisfy { same($0, $1) }
        case let (x as NSNumber, y as NSNumber):
            return CFGetTypeID(x) == CFBooleanGetTypeID() || CFGetTypeID(y) == CFBooleanGetTypeID() ? x == y : abs(x.doubleValue - y.doubleValue) < 0.000_1
        case let (x as String, y as String): return x == y
        case (is NSNull, is NSNull): return true
        default: return false
        }
    }
}
