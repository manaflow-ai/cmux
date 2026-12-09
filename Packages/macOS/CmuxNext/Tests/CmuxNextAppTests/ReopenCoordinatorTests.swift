import CmuxNextDaemonService
import Foundation
import Testing

@MainActor
@Suite(.serialized)
struct ReopenCoordinatorTests {
    @Test func rapidBurstClaimsDistinctItemsAndSkipsUntilRemoved() {
        let coordinator = ReopenCoordinator()
        var closedItems = ["c4", "c3", "c2", "c1"]

        func pickNext() -> String? {
            coordinator.pruneRemoved(machineID: "local", liveClosedIDs: Set(closedItems))
            return closedItems.first { !coordinator.isClaimed(machineID: "local", itemID: $0) }
        }

        // Four rapid Cmd+Shift+T presses before any RPC finishes claim 4 distinct items.
        var picked: [String] = []
        for _ in 0..<4 {
            let next = try? #require(pickNext())
            guard let next else { break }
            #expect(coordinator.tryClaim(machineID: "local", itemID: next))
            picked.append(next)
        }
        #expect(picked == ["c4", "c3", "c2", "c1"])
        #expect(pickNext() == nil)
        // Duplicate claim on an already-claimed item is rejected.
        #expect(!coordinator.tryClaim(machineID: "local", itemID: "c4"))

        // Even after c4's RPC succeeds, while closedItems still contains c4 it remains excluded.
        coordinator.finishClaim(machineID: "local", itemID: "c4", succeeded: true, stillPresent: true)
        #expect(coordinator.isClaimed(machineID: "local", itemID: "c4"))
        #expect(pickNext() == nil)

        // Once session.events drops c4, pruning clears its awaitingRemoval claim cleanly.
        closedItems.removeAll { $0 == "c4" }
        coordinator.pruneRemoved(machineID: "local", liveClosedIDs: Set(closedItems))
        #expect(!coordinator.isClaimed(machineID: "local", itemID: "c4"))
    }

    @Test func failedReopenReleasesClaimForRetry() {
        let coordinator = ReopenCoordinator()
        #expect(coordinator.tryClaim(machineID: "local", itemID: "c1"))
        #expect(coordinator.isClaimed(machineID: "local", itemID: "c1"))

        coordinator.finishClaim(machineID: "local", itemID: "c1", succeeded: false, stillPresent: true)
        #expect(!coordinator.isClaimed(machineID: "local", itemID: "c1"))
        #expect(coordinator.tryClaim(machineID: "local", itemID: "c1"))
    }

    @Test func reopenLaneSerializesPerMachineInPressOrder() async throws {
        let coordinator = ReopenCoordinator()
        var order: [String] = []
        let (firstGate, firstContinue) = AsyncStream<Void>.makeStream()
        let (firstEntered, markFirstEntered) = AsyncStream<Void>.makeStream()

        let task1 = Task { @MainActor in
            try await coordinator.runOnReopenLane(machineID: "local") {
                order.append("start-1")
                markFirstEntered.yield(())
                markFirstEntered.finish()
                for await _ in firstGate { break }
                order.append("end-1")
                return 1
            }
        }
        for await _ in firstEntered { break }

        let task2 = Task { @MainActor in
            try await coordinator.runOnReopenLane(machineID: "local") {
                order.append("start-2")
                order.append("end-2")
                return 2
            }
        }
        let task3 = Task { @MainActor in
            try await coordinator.runOnReopenLane(machineID: "local") {
                order.append("start-3")
                order.append("end-3")
                return 3
            }
        }
        // Another machine does not wait on local's lane.
        let otherMachine = try await coordinator.runOnReopenLane(machineID: "remote") {
            order.append("remote")
            return 99
        }
        #expect(otherMachine == 99)

        firstContinue.yield(())
        firstContinue.finish()
        #expect(try await task1.value == 1)
        #expect(try await task2.value == 2)
        #expect(try await task3.value == 3)
        #expect(order == ["start-1", "remote", "end-1", "start-2", "end-2", "start-3", "end-3"])
    }

    @Test func immediateCloseThenReopenWaitsForNewClosedItem() async {
        let coordinator = ReopenCoordinator(recordArrivalTimeout: .seconds(2))
        var closedItems = ["old_a"]
        let (deltaStream, deltaReady) = AsyncStream<Void>.makeStream()

        // Cmd+W starts synchronously in the close gesture's turn.
        let token = coordinator.beginClose(machineID: "local", closedIDs: Set(closedItems))
        #expect(coordinator.shouldQueueReopen)

        // Immediate Cmd+Shift+T queues instead of picking stale "old_a".
        let reopenTask = Task { @MainActor in
            await coordinator.enqueueReopen(
                pickAndClaim: {
                    let chosen = closedItems.first { !coordinator.isClaimed(machineID: "local", itemID: $0) }
                    guard let chosen, coordinator.tryClaim(machineID: "local", itemID: chosen) else { return nil }
                    return { chosen }
                },
                fallback: { "empty" }
            )
        }

        // Close finishes and session.events delivers "new_b" a moment later.
        let closeFinish = Task { @MainActor in
            await coordinator.endClose(
                token,
                succeeded: true,
                currentClosedIDs: { Set(closedItems) },
                waitForClosedChange: { _ in
                    for await _ in deltaStream { break }
                }
            )
        }

        await Task.yield()
        closedItems.insert("new_b", at: 0)
        deltaReady.yield(())
        deltaReady.finish()

        await closeFinish.value
        let reopened = await reopenTask.value
        #expect(reopened == "new_b")
        #expect(!coordinator.hasPendingCloses)
        #expect(!coordinator.hasQueuedReopens)
    }

    @Test func burstCloseThenBurstReopenRestoresAllThreeInLifoOrder() async {
        let coordinator = ReopenCoordinator(recordArrivalTimeout: .seconds(2))
        // A main-actor box: the concurrent endClose calls below read it without sending a captured var.
        let closed = ClosedItemsBox(["old_a"])
        let (deltaStream, deltaReady) = AsyncStream<Void>.makeStream()

        // 3 rapid Cmd+W presses before any close completes.
        let t1 = coordinator.beginClose(machineID: "local", closedIDs: Set(closed.items))
        let t2 = coordinator.beginClose(machineID: "local", closedIDs: Set(closed.items))
        let t3 = coordinator.beginClose(machineID: "local", closedIDs: Set(closed.items))

        // 3 rapid Cmd+Shift+T presses immediately after.
        func enqueueOne() -> Task<String, Never> {
            Task { @MainActor in
                await coordinator.enqueueReopen(
                    pickAndClaim: {
                        let chosen = closed.items.first { !coordinator.isClaimed(machineID: "local", itemID: $0) }
                        guard let chosen, coordinator.tryClaim(machineID: "local", itemID: chosen) else { return nil }
                        return { chosen }
                    },
                    fallback: { "empty" }
                )
            }
        }
        let r1 = enqueueOne()
        let r2 = enqueueOne()
        let r3 = enqueueOne()

        let endAll = Task { @MainActor in
            async let e1: Void = coordinator.endClose(t1, succeeded: true, currentClosedIDs: { Set(closed.items) }, waitForClosedChange: { isReady in
                for await _ in deltaStream where isReady() { break }
            })
            async let e2: Void = coordinator.endClose(t2, succeeded: true, currentClosedIDs: { Set(closed.items) }, waitForClosedChange: { isReady in
                for await _ in deltaStream where isReady() { break }
            })
            async let e3: Void = coordinator.endClose(t3, succeeded: true, currentClosedIDs: { Set(closed.items) }, waitForClosedChange: { isReady in
                for await _ in deltaStream where isReady() { break }
            })
            _ = await (e1, e2, e3)
        }

        await Task.yield()
        closed.items = ["c3", "c2", "c1", "old_a"]
        deltaReady.yield(())
        deltaReady.yield(())
        deltaReady.yield(())
        deltaReady.finish()

        await endAll.value
        let results = await [r1.value, r2.value, r3.value]
        #expect(results == ["c3", "c2", "c1"])
    }

    @Test func failedCloseUnblocksReopenWithoutWaitingForClosedRecord() async {
        let coordinator = ReopenCoordinator(recordArrivalTimeout: .seconds(10))
        let closedItems = ["old_a"]
        let token = coordinator.beginClose(machineID: "local", closedIDs: Set(closedItems))

        var waitedForDelta = false
        await coordinator.endClose(
            token,
            succeeded: false,
            currentClosedIDs: { Set(closedItems) },
            waitForClosedChange: { _ in waitedForDelta = true }
        )

        #expect(!waitedForDelta)
        #expect(!coordinator.hasPendingCloses)
    }

    @Test func reopenWaitsForInFlightCloseSizingPerMachine() async {
        let coordinator = ReopenCoordinator()
        coordinator.beginCloseSizing(machineID: "local")
        coordinator.beginCloseSizing(machineID: "local")
        var order: [String] = []
        let (entered, markEntered) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let waiter = Task { @MainActor in
            markEntered.yield(())
            markEntered.finish()
            await coordinator.waitForPendingCloseSizing(machineID: "local")
            order.append("reopen-local")
        }
        for await _ in entered { break }
        await coordinator.waitForPendingCloseSizing(machineID: "remote")
        order.append("reopen-remote")
        coordinator.endCloseSizing(machineID: "local")
        order.append("sizing-1-done")
        coordinator.endCloseSizing(machineID: "local")
        await waiter.value
        #expect(order == ["reopen-remote", "sizing-1-done", "reopen-local"])
    }

    @Test func cancellingCloseSizingWaitUnblocksLaneWithoutWedging() async throws {
        let coordinator = ReopenCoordinator()
        coordinator.beginCloseSizing(machineID: "local")
        let (entered, markEntered) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let first = Task { @MainActor in
            try await coordinator.runOnReopenLane(machineID: "local") {
                markEntered.yield(())
                markEntered.finish()
                await coordinator.waitForPendingCloseSizing(machineID: "local")
                try Task.checkCancellation()
                return "first"
            }
        }
        for await _ in entered { break }
        await Task.yield()
        first.cancel()
        do {
            _ = try await first.value
            Issue.record("expected cancelled reopen waiter to throw CancellationError")
        } catch is CancellationError {}

        // Reopen lane must still advance for subsequent reopens after cancellation.
        let second = try await coordinator.runOnReopenLane(machineID: "local") { "second" }
        #expect(second == "second")
        // Settling the original close-sizing later must not double-resume.
        coordinator.endCloseSizing(machineID: "local")
        #expect(!coordinator.isReopeningTabs(machineID: "local"))
        coordinator.beginTabReopen(machineID: "local")
        coordinator.beginTabReopen(machineID: "local")
        #expect(coordinator.isReopeningTabs(machineID: "local"))
        coordinator.endTabReopen(machineID: "local")
        #expect(coordinator.isReopeningTabs(machineID: "local"))
        coordinator.endTabReopen(machineID: "local")
        #expect(!coordinator.isReopeningTabs(machineID: "local"))
    }
}

@MainActor
private final class ClosedItemsBox {
    var items: [String]
    init(_ items: [String]) { self.items = items }
}

@MainActor
private final class ClosedItemsBox {
    var items: [String]
    init(_ items: [String]) { self.items = items }
}
