import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextCloud
import Foundation
import Testing

/// A project-less Cloud start's GitHub login against its clone, open, hand-off and first prompt (``CloudStartGitHubLogin``).
/// RED before: Swift evaluated `cloneRepository`'s `gitHubLogin:` argument even with nothing to clone, so every home chat
/// waited for the whole carry before it opened. A repository start carries before its clone; a home or plain start opens and
/// hands off its page while the carry runs, and only its first prompt waits for it.
@Suite
@MainActor
struct CloudStartGitHubLoginOrderTests {
    /// What the start did, in order.
    @MainActor final class Log { var events: [String] = [] }

    /// A carry that ends only when the test lets it.
    @MainActor final class Carry {
        let log: Log
        private var release: CheckedContinuation<Void, Never>?
        private var released = false
        init(_ log: Log) { self.log = log }
        func run() async -> CloudDaemon.GitHubLoginCarry? {
            log.events.append("login begins")
            if !released { await withCheckedContinuation { release = $0 } }
            log.events.append("login carried")
            return .carried(login: "octocat")
        }
        func finish() { released = true; release?.resume(); release = nil }
    }

    private static func start(_ extra: [String: Any]) throws -> AgentPaneCloudStart {
        try #require(AgentPaneCloudStart(params: ["task": "t", "harness": "claude", "key": UUID().uuidString].merging(extra) { $1 }))
    }

    @Test func onlyAStartThatClonesCarriesTheLoginBeforeItsClone() throws {
        #expect(try Self.start(["cwd": "github:acme/api"]).repository != nil)
        #expect(try Self.start(["home": true]).repository == nil)
        #expect(try Self.start([:]).repository == nil)
    }

    @Test func aRepositoryStartClonesOnlyAfterTheLoginIsCarried() async throws {
        let log = Log(), carry = Carry(log)
        let start = try Self.start(["cwd": "github:acme/api"])
        let login = CloudStartGitHubLogin(clones: start.repository != nil) { await carry.run() }
        #expect(login.beside == nil)
        #expect(login.firstPromptHold == nil, "a repository start has no first-prompt hold: it carries before its clone")

        let cloning = Task { @MainActor in
            try await login.clone { given in
                log.events.append("clone with \(AgentPaneGitHubLogin(carry: given))")
                return "/home/cmux/work/api"
            }
        }
        while !log.events.contains("login begins") { await Task.yield() }
        for _ in 0..<20 { await Task.yield() }
        #expect(!log.events.contains(where: { $0.hasPrefix("clone") }), "clone must wait until the login is carried")

        carry.finish()
        let cwd = try await cloning.value
        #expect(cwd == "/home/cmux/work/api")
        #expect(log.events == ["login begins", "login carried", "clone with carried(login: Optional(\"octocat\"))"])
    }

    @Test(arguments: [true, false])
    func aHomeStartOpensAndHandsOffBeforeTheLoginAndOnlyItsFirstPromptWaits(home: Bool) async throws {
        let log = Log(), carry = Carry(log)
        let start = try Self.start(home ? ["home": true] : [:])
        let login = CloudStartGitHubLogin(clones: start.repository != nil) { await carry.run() }
        // Nothing to clone: no folder, and the clone never waits for the login.
        #expect(try await login.clone { _ in log.events.append("clone"); return "never" } == nil)
        // The chat's page: its seed's first prompt holds on the carry; the open and hand-off go now.
        let (seed, handOff) = AgentPaneSeedSource.handingOffDraft(AgentPaneSeed(prompt: "fix the build")) { nil }
        seed.firstPromptHold = login.firstPromptHold
        log.events.append("open")
        handOff(true)
        let taken = await seed.take()
        log.events.append("page handshake")
        #expect(taken?.prompt == "fix the build")
        let hold = try #require(seed.firstPromptHold, "the first prompt must wait for the login")
        // The first prompt waits on the carry; it goes only after the login is on the machine.
        let prompt = Task { @MainActor in await hold(); log.events.append("first prompt") }
        while !log.events.contains("login begins") { await Task.yield() }
        for _ in 0..<20 { await Task.yield() }
        #expect(!log.events.contains("first prompt"))
        carry.finish()
        await prompt.value
        #expect(log.events == ["login begins", "open", "page handshake", "login carried", "first prompt"]
            || log.events == ["open", "page handshake", "login begins", "login carried", "first prompt"])
        #expect(!log.events.contains("clone"))
        let carried = try #require(log.events.firstIndex(of: "login carried")), prompted = try #require(log.events.firstIndex(of: "first prompt"))
        #expect(try #require(log.events.firstIndex(of: "page handshake")) < carried, "the page handed off before the login finished")
        #expect(carried < prompted, "the first prompt never goes before the login")
    }
}
