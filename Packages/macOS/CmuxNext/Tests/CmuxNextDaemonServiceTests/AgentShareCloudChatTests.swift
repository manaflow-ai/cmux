import CmuxNextActions
import CmuxNextDaemon
@testable import CmuxNextDaemonService
import Foundation
import Testing

/// Share a Cloud chat (cloud multiplayer lane C): a chat on the person's own Cloud machine is
/// shared through that machine's daemon like this Mac's; one on a teammate's machine is refused
/// before any token is minted, and a machine whose daemon names no share room is refused before
/// a token goes to it. Before, every chat off this Mac was refused "Only a chat on this Mac can be
/// shared."
@MainActor @Suite struct AgentShareCloudChatTests {
    /// Counts the owner tokens minted: a refused share mints none.
    @MainActor final class Host: AgentShareHost {
        var minted = 0
        func shareTab(surface: SurfaceID) -> TabModel? { nil }
        func shareTab(id: String) -> TabModel? { nil }
        func shareTabID(showing session: String) -> String? { nil }
        var shareFocusedTabID: String? { nil }
        func shareConnection(holding tab: TabModel) -> DaemonConnection? { nil }
        func shareIsOnThisMac(_ tab: TabModel) -> Bool { false }
        var shareLocalConnection: DaemonConnection? { nil }
        func shareOwnerToken(api: URL?) async -> String? { minted += 1; return "token" }
        func shareCopy(_ text: String) {}
        func shareNotice(_ message: String) {}
    }

    static func cloudChat(owner: Bool?) -> AgentShareChat {
        AgentShareChat(surface: 3, session: "acp_1", connection: nil, isLocal: false, title: "Cloud chat",
                       cloudOwner: owner.map { owned -> @MainActor @Sendable () async -> Bool in { owned } })
    }

    @Test func aChatOnAnotherMachineThatIsNoCloudMachineIsNotShareable() {
        #expect(!Self.cloudChat(owner: nil).shareable)
        #expect(Self.cloudChat(owner: false).shareable, "the owner check runs on the link, before any token")
        #expect(AgentShareChat(surface: 1, connection: nil).shareable)
    }

    @Test func aTeammatesCloudChatIsRefusedBeforeATokenIsMinted() async {
        let host = Host()
        await #expect(throws: AgentShareNotCloudOwner.self) {
            _ = try await AgentShareActions.create(Self.cloudChat(owner: false), ttl: nil, uses: nil, host: host)
        }
        #expect(host.minted == 0)
        let failure = AgentShareStrings.failure(AgentShareNotCloudOwner())
        #expect(failure.code == "share.not_owner")
    }

    @Test func anOwnedCloudChatWithNoRoomIsRefusedBeforeATokenGoesToTheMachine() async {
        let host = Host()
        await #expect(throws: AgentShareCloudRoomMissing.self) {
            _ = try await AgentShareActions.create(Self.cloudChat(owner: true), ttl: nil, uses: nil, host: host)
        }
        #expect(host.minted == 0)
        #expect(AgentShareStrings.failure(AgentShareCloudRoomMissing()).code == "share.room_unconfigured")
    }

    @Test func dictionaryCompactedMatchesMirrorSemantics() {
        let noneStr: String? = nil
        let someStr: String? = "hello"
        let nestedNil: Int?? = .some(nil)
        let nestedSome: Int?? = .some(.some(7))
        let input: [String: Any] = [
            "plain": 42,
            "none": noneStr as Any,
            "some": someStr as Any,
            "nestedNil": nestedNil as Any,
            "nestedSome": nestedSome as Any,
            "flag": true,
        ]
        let actual = input.compacted
        let ref: [String: Any] = input.compactMapValues { value in
            let mirror = Mirror(reflecting: value)
            guard mirror.displayStyle == .optional else { return value }
            return mirror.children.first?.value
        }
        #expect(Set(actual.keys) == Set(ref.keys))
        #expect(actual["plain"] as? Int == 42)
        #expect(actual["some"] as? String == "hello")
        #expect(actual["flag"] as? Bool == true)
        #expect(actual["none"] == nil)
        #expect(actual["nestedNil"] != nil) // Mirror unwraps one level -> Int?.none is non-nil Any
        #expect((actual["nestedSome"] as? Int?) == 7)
    }

    @Test func agentShareInvitesRoleAndNormalMatchReferenceParity() {
        let roles: [String?] = [
            nil, "", "   \t  ", "view", " View ", "\tTALK", "DrIvE", "admin",
            "\u{00A0}view\u{00A0}", "tal\u{212A}", "view\n", "views",
        ]
        for input in roles {
            let ref: String? = {
                guard let text = input?.trimmingCharacters(in: .whitespaces).lowercased(), !text.isEmpty else { return "talk" }
                return ["view", "talk", "drive"].contains(text) ? text : nil
            }()
            #expect(AgentShareInvites.role(input) == ref, "role: \(String(describing: input))")
        }
        let accounts = ["", "  ", " @Theo ", "ALICE@CMUX.COM\n", "already@lower.io", "\u{00A0}Üser@Ex.com\u{00A0}", "a\u{212A}"]
        for acc in accounts {
            #expect(AgentShareInvites.normal(acc) == acc.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        }
    }
}
