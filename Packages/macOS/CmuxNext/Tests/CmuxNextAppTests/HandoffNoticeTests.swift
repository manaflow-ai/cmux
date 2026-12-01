import AppKit
@testable import CmuxNextApp
@testable import CmuxNextAccount
import CmuxNextTestSupport
import Foundation
import Testing

/// A chat handed off to a Cloud machine is followed by the app-level waiter on the hand-off store's
/// `/wait` (``SandboxRunFollower`` with ``SandboxRunFollower/Source/handoffs(wait:)``). The follower's
/// rules and their cases are Rust's (cmux-tui/crates/cmux-cloud-tasks); these cases cover
/// ``HandoffNotices``: its banner, its list call and what it hands the follower.
@Suite(.serialized)
@MainActor
struct HandoffNoticeTests {
    /// The store's `/wait`, scripted per hand-off: each call takes the next answer, the last repeats.
    actor Store {
        var answers: [String: [Result<String, CloudAPIError>]] = [:]
        private(set) var afters: [Int?] = []

        func script(_ id: String, _ answers: [Result<String, CloudAPIError>]) { self.answers[id] = answers }

        func wait(_ id: String, after: Int?) throws -> Data {
            afters.append(after)
            guard var queue = answers[id], let first = queue.first else { throw CloudAPIError.http(status: 404, code: nil, message: nil) }
            if queue.count > 1 { queue.removeFirst(); answers[id] = queue }
            return Data(try first.get().utf8)
        }
    }

    static let id = "ho_0123456789abcdef0123"

    /// A `{handoff}` answer; `turn` and `state` nil leave them out (the store before turns).
    static func handoff(_ status: String, version: Int, turn: Int? = 1, state: String? = "open", summary: String? = nil,
                        id: String = id) -> Result<String, CloudAPIError> {
        var handoff: [String: Any] = ["id": id, "sessionId": "s1", "status": status, "version": version, "summary": summary ?? NSNull()]
        if let turn { handoff["turn"] = turn }
        if let state { handoff["state"] = state }
        return .success(String(decoding: (try? JSONSerialization.data(withJSONObject: ["handoff": handoff])) ?? Data(), as: UTF8.self))
    }

    private func defaults() throws -> UserDefaults {
        try #require(UserDefaults(testSuiteName: "HandoffNoticeTests.\(UUID().uuidString)"))
    }

    /// A list call held until the test answers it.
    actor HeldList {
        private var callers: [CheckedContinuation<Void, Never>] = []
        private var calls = 0

        /// Returns once the list was called.
        func called() async {
            if calls > 0 { return }
            await withCheckedContinuation { callers.append($0) }
        }

    }

    @MainActor final class Account { var user: String? = "u1" }
    private static var kept: [AppServices] = []

    @Test func aSignOutEndsTheListCallAndItsLateAnswerFollowsNothing() async throws {
        let store = Store(), held = HeldList(), account = Account()
        await store.script(Self.id, [Self.handoff("running", version: 2)])
        let (notices, follower) = try notices(held, account, store: store)
        notices.followAccount("u1")
        await held.called()
        let call = try #require(notices.listing)
        account.user = nil
        notices.followAccount(nil)
        #expect(call.isCancelled)
        #expect(notices.listing == nil)
        await held.respond([Self.listEntry(status: "running")])
        await call.value
        #expect(!follower.knows(Self.id))
        #expect(!follower.isPolling(Self.id))
        #expect(await store.afters.isEmpty)
    }

    @Test func aListAnsweredAfterCloudWentOffOrAnotherUserSignedInFollowsNothing() async throws {
        for later in [nil, "u2"] as [String?] {
            let store = Store(), held = HeldList(), account = Account()
            await store.script(Self.id, [Self.handoff("running", version: 2)])
            let (notices, follower) = try notices(held, account, store: store)
            notices.followAccount("u1")
            await held.called()
            let call = try #require(notices.listing)
            // The account changed, and its observer has not run yet.
            account.user = later
            await held.respond([Self.listEntry(status: "running")])
            await call.value
            #expect(!follower.knows(Self.id), "user \(later ?? "none")")
            #expect(await store.afters.isEmpty)
            notices.stop()
        }
    }

    @Test func aListAnsweredForTheSameUserIsFollowed() async throws {
        let store = Store(), held = HeldList(), account = Account()
        await store.script(Self.id, [Self.handoff("running", version: 2), .failure(.http(status: 404, code: nil, message: nil))])
        let (notices, follower) = try notices(held, account, store: store)
        notices.followAccount("u1")
        await held.called()
        let call = try #require(notices.listing)
        await held.respond([Self.listEntry(status: "running")])
        await call.value
        await settle(follower)
        #expect(await store.afters == [nil, 2])
        notices.stop()
    }

    @Test func onlyStoreIDsReachThePath() {
        #expect(CloudOwnerAPIClient.isHandoffID(Self.id))
        #expect(!CloudOwnerAPIClient.isHandoffID("ho_../../v1/cloud"))
        #expect(!CloudOwnerAPIClient.isHandoffID("ho_0123456789ABCDEF0123"))
    }
}
