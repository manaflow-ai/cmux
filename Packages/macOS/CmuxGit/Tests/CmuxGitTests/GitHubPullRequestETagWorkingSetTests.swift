import Foundation
import Testing
@testable import CmuxGit

/// The sidebar poller reads every workspace branch's `pulls?head=` once a poll interval, in a cycle.
/// GitHub charges a 200 and not a 304, so the coordinator's ETag cache must hold the whole cycle:
/// a cache smaller than the working set, evicting oldest-first, drops each entry just before its
/// next read and every poll is charged to the user's own `gh` login (128 entries before this; Leo's
/// login, 2026-12-03, showed ~68 REST a minute no log attributed).
@Suite(.serialized)
struct GitHubPullRequestETagWorkingSetTests {
    private func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [GitHubPullRequestETagServerURLProtocol.self]
        configuration.timeoutIntervalForRequest = 5
        configuration.timeoutIntervalForResource = 5
        return URLSession(configuration: configuration)
    }

    /// Polls `branches` distinct `pulls?head=` endpoints in order, `rounds` times, through one
    /// default-sized coordinator; returns what GitHub would charge and what it answered 304.
    private func cyclicPoll(branches: Int, rounds: Int, bodyBytes: Int) async -> (charged: Int, notModified: Int) {
        GitHubPullRequestETagServerURLProtocol.reset(bodyBytes: bodyBytes)
        let coordinator = GitHubPullRequestRequestCoordinator(session: makeSession())
        for _ in 0..<rounds {
            for branch in 0..<branches {
                _ = await coordinator.response(
                    endpoint: "repos/manaflow-ai/cmux/pulls?head=manaflow-ai:lane-\(branch)&state=all",
                    authHeader: "Bearer test-token"
                )
            }
        }
        return GitHubPullRequestETagServerURLProtocol.counts()
    }

    /// `[]` (a branch with no pull request) for N = 64, 128, 200 and 500; the duress row is N = 500
    /// branches each answering a 20 KB body (an open pull request's JSON), 10 MB in all.
    @Test(arguments: [(64, 2), (128, 2), (200, 2), (500, 2), (500, 20_000)])
    func cyclicPollOnlyPaysForTheFirstRound(branches: Int, bodyBytes: Int) async {
        let rounds = 5
        let counts = await cyclicPoll(branches: branches, rounds: rounds, bodyBytes: bodyBytes)
        print("etag-working-set N=\(branches) body=\(bodyBytes)B rounds=\(rounds) "
              + "charged=\(counts.charged) notModified=\(counts.notModified) "
              + "of=\(branches * rounds)")
        #expect(counts.charged == branches)
        #expect(counts.notModified == branches * (rounds - 1))
    }
}
