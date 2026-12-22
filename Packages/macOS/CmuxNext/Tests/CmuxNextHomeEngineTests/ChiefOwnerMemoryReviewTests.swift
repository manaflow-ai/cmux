import CmuxNextCompat
import Foundation
@testable import CmuxNextHomeEngine
import Testing

/// Exercise the actual owner launch payload through the linked Home rules.
/// A stale app library accepts the request but silently drops both preferences.
struct ChiefOwnerMemoryReviewTests {
    private func preferences(_ overrides: [String: String]) throws -> [String: String] {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let home = ChiefHome(root: root, isolated: true)
        let process = overrides.merging(["CMUX_NEXT_MUX_HOST": "/bin/sh", "MUX_HARNESS": "pi"]) { old, _ in old }
        let value = try #require(ChiefConversationOwner.brainsValue(home: home, process: process, resources: nil))
        let payload = try JSONSerialization.jsonObject(with: Data(value.utf8))
        let dictionary = try #require(payload as? [String: Any])
        #expect(!value.contains("review-test-secret"))
        return try #require(dictionary["app"] as? [String: String])
    }

    @Test func reviewModelAndOptOutReachTheOwnerWithoutCredentials() throws {
        let model = "direct:morph-ultra/morph-kimik31"
        let app = try preferences([
            "OPTCHAT_MEMORY_REVIEW": "0",
            "OPTCHAT_MEMORY_REVIEW_MODEL": model,
            "MORPH_API_KEY": "review-test-secret",
            "OPTCHAT_COMPACTOR_MODEL": "other",
        ])
        #expect(app["harness"] == "pi")
        #expect(app["memory_review"] == "0")
        #expect(app["memory_review_model"] == model)
        #expect(app["compactor_model"] == nil)
    }

    @Test func absentAndEmptyPreferencesLeaveDefaultsAlone() throws {
        for overrides in [[:], ["OPTCHAT_MEMORY_REVIEW": "", "OPTCHAT_MEMORY_REVIEW_MODEL": ""]] {
            let app = try preferences(overrides)
            #expect(app["memory_review"] == nil)
            #expect(app["memory_review_model"] == nil)
        }
    }
}
