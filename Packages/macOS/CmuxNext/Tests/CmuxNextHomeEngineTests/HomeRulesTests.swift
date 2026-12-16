import CmuxNextHomeModel
import Testing

/// The Swift caller of the Rust home rules (cmux-home-rules over cmux_home_call): it
/// round-trips the foundation's `ops.list` and maps the C ABI's error statuses. The op
/// cases themselves are the Rust tests. `ops.list` answers every op sorted within its area,
/// the `ops` area first (Rust `ops::op_names`), so it starts with the foundation's own ops,
/// `ops.classes` (RFD 0226 piece 2, #71195) and `ops.list`.
@Suite struct HomeRulesTests {
    @Test func opsListRoundTrips() throws {
        let names: [String] = try HomeRules.call("ops.list", HomeRules.Empty())
        #expect(Array(names.prefix(2)) == ["ops.classes", "ops.list"], "\(names.prefix(4))")
        #expect(HomeRules.abiVersion >= 1)
    }

    @Test func rawJSONRoundTrips() throws {
        let reply = try HomeRules.callJSON("ops.list", "{}")
        #expect(reply.hasPrefix("[\"ops.classes\",\"ops.list\""), "\(reply.prefix(60))")
    }

    @Test func errorsThrow() {
        #expect(throws: HomeRulesError(op: "nope.nope", code: .unknownOp, detail: nil)) {
            try HomeRules.callJSON("nope.nope", "{}")
        }
        #expect(throws: HomeRulesError(op: "ops.list", code: .invalidRequest, detail: nil)) {
            try HomeRules.callJSON("ops.list", "[]")
        }
    }
}
