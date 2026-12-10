import Foundation
import Testing
@testable import CmuxMobileLive

/// `list-workspaces-page-bytes-v1`: pages after the first ask for the bytes the last reply came at in two seconds.
@Suite struct ListPageSizerTests {
    final class Asked: @unchecked Sendable {
        var params: [[String: Any]] = []
    }

    @Test func aPageAfterTheFirstAsksForTwoSecondsOfTheLastReplysRate() async throws {
        let asked = Asked()
        let sizer = ListPageSizer()
        let reply = Data(repeating: 0x20, count: 64 * 1024)
        let request = ListPageSizer.sizing(sizer) { json in
            asked.params.append((try? JSONSerialization.jsonObject(with: json)) as? [String: Any] ?? [:])
            return reply
        }
        _ = try await request(JSONSerialization.data(withJSONObject: ["limit": 100_000, "after": 10]))
        #expect(asked.params[0]["page_bytes"] == nil, "nothing measured yet")
        await sizer.note(textBytes: 100_000, took: .milliseconds(500))
        _ = try await request(JSONSerialization.data(withJSONObject: ["limit": 100_000, "after": 20]))
        #expect(asked.params[1]["page_bytes"] as? Int == 400_000)
        _ = try await request(JSONSerialization.data(withJSONObject: ["limit": 100_000, "since": ["epoch": 1, "seq": 2]]))
        #expect(asked.params[2]["page_bytes"] == nil, "a catch-up is not a page")
    }

    @Test func aDaemonWithoutTheCapabilityIsAskedAsBefore() async throws {
        let asked = Asked()
        let request = ListPageSizer.sizing(nil) { json in
            asked.params.append((try? JSONSerialization.jsonObject(with: json)) as? [String: Any] ?? [:])
            return Data("{}".utf8)
        }
        _ = try await request(JSONSerialization.data(withJSONObject: ["limit": 100_000, "after": 10]))
        _ = try await request(JSONSerialization.data(withJSONObject: ["limit": 100_000, "after": 20]))
        #expect(asked.params.allSatisfy { $0["page_bytes"] == nil })
    }
}
