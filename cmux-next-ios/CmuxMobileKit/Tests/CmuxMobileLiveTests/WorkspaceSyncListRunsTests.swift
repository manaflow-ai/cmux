import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// The Workspaces list's lists coalesce (``ListRuns``): a caller waits for at most the list out and one
/// more, the lists asked for while one is out share one more, and a pull joins a list already out. Before,
/// every caller waited for the refresh task's whole chain, and every list asked for while another was out
/// (chats, creation, arrangement) added one to it, so Workspaces' pull to refresh on a busy Mac waited
/// tens of seconds (Aziz's iPhone, 2026-12-05: "it also gets stuck on spinning every time").
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1))) struct WorkspaceSyncListRunsTests {
    /// What each caller saw: how many of the test's lists had answered when it returned.
    @MainActor
    final class Calls {
        var asking = 0
        var returned: [Int: Int] = [:]
        var failure: String?
    }

    /// A sync bound to a Mac whose next lists the test holds, after the bind's own (its setup's list,
    /// then the order and pins read with one more).
    private func boundSync() async -> (WorkspaceSync, ListPace) {
        let pace = ListPace()
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        await sync.bind(PacedDaemonChannel(mac: "m", pace: pace), macID: "m", owner: MockMacLink())
        await until { pace.answers("m") >= 2 }
        await sync.waitForUpdates()
        pace.set(.held, for: "m")
        return (sync, pace)
    }

    private func until(_ done: () -> Bool) async {
        // No deadline of its own: the suite's time limit bounds a hang.
        while !done(), !Task.isCancelled { try? await Task.sleep(for: .milliseconds(1)) } // test: polls the condition
    }

    /// Lets every pending hop run, for checks that nothing more comes.
    private func settle() async {
        for _ in 0..<25 { try? await Task.sleep(for: .milliseconds(2)) } // test: a window for a list that must not come
    }

    /// A caller waits for the list it needs and no more, however many lists are asked for after it. The
    /// first asks while nothing is out and waits for list 1; each of five more, asked while list N is out
    /// (as chats, creation and the arrangement do on a busy Mac), waits for list N + 1 only. Before, every
    /// one of them waited for all six.
    @Test func aCallerWaitsForAtMostOneMoreListHoweverManyComeAfterIt() async {
        let (sync, pace) = await boundSync()
        let answered = pace.answers("m"), asked = pace.lists("m")
        let calls = Calls()
        Task {
            calls.asking += 1
            await sync.refresh()
            calls.returned[0] = pace.answers("m") - answered
        }
        await until { pace.held("m") == 1 }
        for round in 1...5 {
            Task {
                calls.asking += 1
                _ = try? await sync.listNow()
                calls.returned[round] = pace.answers("m") - answered
            }
            // It has asked (each runs on the main actor up to its wait) before list `round` answers.
            await until { calls.asking == round + 1 }
            pace.release("m")
            await until { pace.held("m") == 1 }
        }
        pace.release("m")
        await until { calls.returned.count == 6 }
        #expect(calls.returned[0] == 1, "the first caller waited for \(calls.returned[0] ?? -1) lists, not its own one")
        for round in 1...5 {
            #expect(calls.returned[round] == round + 1,
                    "a caller asking while list \(round) was out returned after \(calls.returned[round] ?? -1) lists")
        }
        #expect(pace.lists("m") - asked == 6)
        await sync.unbind()
    }

    /// Twenty lists asked for while one is out share one more: two lists in all, then none.
    @Test func listsAskedForWhileOneIsOutShareOneMore() async {
        let (sync, pace) = await boundSync()
        let asked = pace.lists("m")
        let calls = Calls()
        Task { _ = try? await sync.listNow() }
        await until { pace.held("m") == 1 }
        for index in 0..<20 {
            Task {
                calls.asking += 1
                _ = try? await sync.listNow()
                calls.returned[index] = pace.lists("m") - asked
            }
        }
        await until { calls.asking == 20 }
        pace.release("m")
        await until { pace.held("m") == 1 }
        #expect(calls.returned.isEmpty, "a caller that asked while list 1 was out returned with it")
        pace.release("m")
        await until { calls.returned.count == 20 }
        await settle()
        #expect(pace.lists("m") - asked == 2, "\(pace.lists("m") - asked) lists for 21 callers")
        #expect(pace.held("m") == 0)
        await sync.unbind()
    }

    /// Pull to refresh joins a list already out (`refresh(joining:)`): ten pulls while one is out add no
    /// list and return with it. The events after that list's position keep the rows current.
    @Test func pullsJoinAListAlreadyOut() async {
        let (sync, pace) = await boundSync()
        let asked = pace.lists("m")
        let calls = Calls()
        Task { await sync.refresh() }
        await until { pace.held("m") == 1 }
        for index in 0..<10 {
            Task {
                calls.asking += 1
                await sync.refresh(joining: true)
                calls.returned[index] = pace.lists("m") - asked
            }
        }
        await until { calls.asking == 10 }
        pace.release("m")
        await until { calls.returned.count == 10 }
        await settle()
        #expect(pace.lists("m") - asked == 1, "pulls that joined a list out asked for \(pace.lists("m") - asked - 1) more")
        #expect(calls.returned.values.allSatisfy { $0 == 1 })
        // With nothing out, a pull lists.
        pace.set(.now, for: "m")
        await sync.refresh(joining: true)
        #expect(pace.lists("m") - asked == 2)
        await sync.unbind()
    }

    /// A list the Mac refuses ends the task: a caller waiting for the next list goes on and reads the
    /// error, and the next ask lists again.
    @Test func aRefusedListEndsEveryWait() async {
        let (sync, pace) = await boundSync()
        let asked = pace.lists("m")
        let done = Calls()
        Task { await sync.refresh() }
        await until { pace.held("m") == 1 }
        Task {
            done.asking += 1
            do { _ = try await sync.listNow() } catch { done.failure = String(describing: error) }
            done.returned[0] = pace.lists("m") - asked
        }
        await until { done.asking == 1 }
        pace.release("m", failing: true)
        await until { done.returned.count == 1 }
        #expect(done.failure != nil, "listNow returned a tree after its list was refused")
        #expect(sync.lastError != nil)
        #expect(done.returned[0] == 1, "a refused list went on to another")
        pace.set(.now, for: "m")
        _ = try? await sync.listNow()
        #expect(sync.lastError == nil)
        #expect(pace.lists("m") - asked == 2)
        await sync.unbind()
    }
}
