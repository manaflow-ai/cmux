import CmuxNextCloud
import Foundation
import Observation
import Testing

/// cmux#82252: after a sign-out and a sign-in the app linked to no Cloud machine until it started again.
@MainActor @Suite struct CloudAccountMomentTests {
    @Observable final class Account {
        var moment = CloudAccountMoment(account: nil, signOuts: 0)
        func signIn(_ account: String) { moment.account = account }
        func signOut() { moment = CloudAccountMoment(account: nil, signOuts: moment.signOuts + 1) }
    }

    /// The person signs out and in again while the first sign-in still waits for its token: the install is bound
    /// again. Held steps only; the time limit is what ends the test when the second sign-in is never seen.
    @Test(.timeLimit(.minutes(1))) func aSignOutAndSignInDuringASlowSignInBindsTheInstallAgain() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let owner = MacTeamAuthOwner(), account = Account(), signIns = AsyncStream<Void>.makeStream()
        let identity = MacInstallIdentity(store: .files(directory: root), transport: owner, deviceName: "Test Mac",
                                          clientVersion: "2.4.0")
        await owner.holdNextOwnToken()
        account.signIn("stack_1|team_1")
        let following = Task {
            await CloudAccountMoment.follow({ account.moment }, began: { _ in
                try? await identity.signedIn(stackUser: "stack_1", session: { "test-session" })
                signIns.continuation.yield(())
            }, ended: { await identity.unbind() })
        }
        defer { following.cancel() }
        await owner.waitUntilHeld()

        await identity.signOut(stackUser: "stack_1", session: { "test-session" })
        account.signOut()
        account.signIn("stack_1|team_1")
        await owner.release()

        var finished = signIns.stream.makeAsyncIterator()
        _ = await finished.next()
        #expect(await finished.next() != nil, "the second sign-in was never seen")
        #expect(try await identity.installToken().isEmpty == false)
    }

    /// One at a time, each end once, and a switch only when no sign-out was between.
    @Test(.timeLimit(.minutes(1))) func everySignInAndItsEndComeOnceAndInOrder() async {
        let account = Account(), steps = AsyncStream<String>.makeStream()
        let following = Task {
            await CloudAccountMoment.follow({ account.moment }, began: { steps.continuation.yield($0 ? "switched" : "began") },
                                            ended: { steps.continuation.yield("ended") })
        }
        defer { following.cancel() }
        var seen = steps.stream.makeAsyncIterator()
        #expect(await seen.next() == "ended")
        account.signIn("stack_1|team_1")
        #expect(await seen.next() == "began")
        account.signIn("stack_1|team_2")
        #expect(await seen.next() == "switched")
        account.signOut()
        #expect(await seen.next() == "ended")
        account.signOut()
        account.signIn("stack_2|team_3")
        #expect(await seen.next() == "began")
        account.signOut()
        account.signIn("stack_2|team_3")
        #expect(await seen.next() == "ended")
        #expect(await seen.next() == "began")
    }
}
