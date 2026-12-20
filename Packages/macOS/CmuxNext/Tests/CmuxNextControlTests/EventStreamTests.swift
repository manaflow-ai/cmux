@testable import CmuxNextControl
import CmuxNextCompat
import CmuxNextSettings
import Darwin
import Foundation
import Testing

/// `events.stream` over the socket, as the `cmux events` CLI and the iOS
/// dogfood launcher use it: ack with the resume cursor, replay after it,
/// name filters, then live events.
@Suite(.serialized) struct EventStreamTests {
    @Test func snapshotCursorThenFilteredReplayAndLiveEvents() throws {
        let router = ControlRouter(identity: testIdentity(), executor: RecordingExecutor(), configuration: .loadTolerant)
        let server = ControlSocketServer(configuration: .init(path: temporarySocketPath(), accessMode: .automation), router: router)
        try server.start()
        defer { server.stop() }
        router.events.publish(name: "other.thing", category: "misc", source: "test", payload: [:])

        // `--snapshot`: the ack carries latest_seq, the launcher's cursor.
        let snapshot = try LineClient(path: server.configuration.path)
        let ack = try JSONValue.parse(Data(snapshot.send(#"{"id":"1","method":"events.stream","params":{"include_heartbeats":false}}"#).utf8))
        #expect(ack["type"] == "ack")
        #expect(ack["resume"]?["latest_seq"] == 1)
        let cursor = try #require(ack["resume"]?["latest_seq"]?.intValue)

        router.events.publish(name: "mobile.rpc.ready", category: "mobile", source: "mobile.host",
                              payload: ["client_id": "c1", "workspace_count": 2])
        router.events.publish(name: "other.thing", category: "misc", source: "test", payload: [:])

        // `--after <cursor> --name mobile.rpc.ready`: replay only the match.
        let waiter = try LineClient(path: server.configuration.path)
        let request = #"{"id":"2","method":"events.stream","params":{"after_seq":\#(cursor),"names":["mobile.rpc.ready"],"include_heartbeats":false}}"#
        let ack2 = try JSONValue.parse(Data(waiter.send(request).utf8))
        #expect(ack2["replay_count"] == 1)
        let event = try JSONValue.parse(Data(waiter.readLine().utf8))
        #expect(event["type"] == "event")
        #expect(event["name"] == "mobile.rpc.ready")
        #expect(event["seq"] == 2)
        #expect(event["payload"]?["client_id"] == "c1")

        // Live: a later matching event arrives on the open stream.
        router.events.publish(name: "mobile.rpc.ready", category: "mobile", source: "mobile.host", payload: ["client_id": "c2"])
        let live = try JSONValue.parse(Data(waiter.readLine().utf8))
        #expect(live["seq"] == 4)
        #expect(live["payload"]?["client_id"] == "c2")
    }

    @Test func busIsBounded() {
        let bus = ControlEventBus(retainLimit: 3)
        for index in 0..<5 { bus.publish(name: "n", category: "c", source: "s", payload: ["i": JSONValue(index)]) }
        let subscription = bus.subscribe(after: 0, names: [], categories: [])
        #expect(subscription.replay.count == 3)
        #expect(subscription.ack["resume"]?["gap"] == true)
        subscription.cancel()
    }

    /// Regression test for the main-thread `ControlEventBus` lock-order deadlock:
    /// `ControlRouter.streamEvents` cancels its `for await event in subscription.events` child
    /// task under Swift's `AsyncTask` status-record lock while main-actor `publish` holds
    /// `ControlEventBus.state` and resumes that same consumer task via `continuation.yield`.
    @Test(.timeLimit(.minutes(1)))
    func concurrentStreamHangupAndMainActorPublishDoNotDeadlock() async {
        let router = ControlRouter(identity: testIdentity(), executor: RecordingExecutor(),
                                   configuration: .loadTolerant)
        let request = ControlRequest(id: .string("1"), method: ControlRouter.eventStreamMethod,
                                     params: ["include_heartbeats": false])
        let stopped = Mutex(false)

        // task-owner: stopped and awaited at the end of this test
        let publisher = Task { @MainActor in
            var index = 0
            while !stopped.withLock({ $0 }) {
                router.events.publish(name: "agent.peer.link", category: "agent", source: "app",
                                      payload: ["i": JSONValue(index)])
                index += 1
                if index.isMultiple(of: 4) { await Task.yield() }
            }
        }

        // concurrency-allow: test stress fan-out racing 4 concurrent streamEvents hangups against main-actor publish
        let sequenceRegressed = await withTaskGroup(of: Bool.self) { workers in
            for _ in 0..<4 {
                workers.addTask {
                    await Self.exerciseStreamHangups(router: router, request: request)
                }
            }
            var regressed = false
            for await workerRegressed in workers where workerRegressed { regressed = true }
            return regressed
        }

        stopped.withLock { $0 = true }
        await publisher.value
        #expect(!sequenceRegressed)
        #expect(router.events.subscriberCount == 0)
    }

    /// Cancelling the iterating consumer task without calling `subscription.cancel()` removes the
    /// subscriber asynchronously through `continuation.onTermination(.cancelled)`.
    @Test(.timeLimit(.minutes(1)))
    func cancelledConsumerRemovesSubscriberWithoutExplicitCancel() async {
        let bus = ControlEventBus()
        for index in 0..<100 {
            let subscription = bus.subscribe(after: nil, names: [], categories: [])
            let ready = AsyncStream<Void>.makeStream()
            // task-owner: cancelled and awaited on the next lines
            let consumer = Task {
                var first = true
                for await _ in subscription.events where first {
                    first = false
                    ready.continuation.yield()
                }
            }
            bus.publish(name: "agent.peer.link", category: "agent", source: "app",
                        payload: ["i": JSONValue(index)])
            var iterator = ready.stream.makeAsyncIterator()
            _ = await iterator.next()
            consumer.cancel()
            await consumer.value
        }

        for _ in 0..<1_000 where bus.subscriberCount != 0 {
            await Task.yield()
        }
        #expect(bus.subscriberCount == 0)
    }

    /// End-to-end socket regression for `cmux events --until "agent.*"` closing its `AF_UNIX`
    /// connection on the first `agent.peer.link` event while the main actor publishes continuous
    /// `agent.peer.link` updates.
    @Test(.timeLimit(.minutes(1)))
    func socketEventStreamCloseDuringMainActorPublishDoesNotDeadlock() async throws {
        let router = ControlRouter(identity: testIdentity(), executor: RecordingExecutor(),
                                   configuration: .loadTolerant)
        let path = temporarySocketPath()
        let server = ControlSocketServer(configuration: .init(path: path, accessMode: .automation),
                                         router: router)
        try server.start()
        defer { server.stop() }
        let stopped = Mutex(false)

        // task-owner: stopped and awaited at the end of this test
        let publisher = Task { @MainActor in
            var index = 0
            while !stopped.withLock({ $0 }) {
                router.events.publish(name: "agent.peer.link", category: "agent", source: "app",
                                      payload: ["peer": "a", "state": "connected", "i": JSONValue(index)])
                index += 1
                await Task.yield()
            }
        }

        let clientError = await Self.runUntilClients(path: path, workers: 4, rounds: 125)
        stopped.withLock { $0 = true }
        await publisher.value
        if let clientError { throw clientError }

        for _ in 0..<1_000 where router.events.subscriberCount != 0 {
            await Task.yield()
        }
        #expect(router.events.subscriberCount == 0)
    }

    private static func runUntilClients(path: String, workers: Int, rounds: Int) async -> (any Error)? {
        await withCheckedContinuation { done in
            // concurrency-allow: external socket client IO on dedicated queues, matching `cmux events` child processes
            DispatchQueue(label: "test.events.until.coordinator").async {
                let group = DispatchGroup()
                let firstError = Mutex<(any Error)?>(nil)
                for worker in 0..<workers {
                    group.enter()
                    // concurrency-allow: one blocking AF_UNIX client worker per simulated `cmux events` caller
                    DispatchQueue(label: "test.events.until.\(worker)").async {
                        defer { group.leave() }
                        do {
                            try Self.readFirstPeerEventRounds(path: path, rounds: rounds)
                        } catch {
                            firstError.withLock { if $0 == nil { $0 = error } }
                        }
                    }
                }
                group.wait()
                done.resume(returning: firstError.withLock { $0 })
            }
        }
    }

    private static func readFirstPeerEventRounds(path: String, rounds: Int) throws {
        for _ in 0..<rounds {
            let client = try LineClient(path: path)
            let ack = try JSONValue.parse(
                Data(client.send(#"{"id":"1","method":"events.stream","params":{}}"#).utf8)
            )
            guard ack["type"] == "ack" else { throw POSIXError(.EBADMSG) }
            while true {
                let line = client.readLine()
                guard !line.isEmpty else { break }
                let frame = try JSONValue.parse(Data(line.utf8))
                if frame["type"] == "event", frame["name"] == "agent.peer.link" {
                    break
                }
            }
        }
    }

    private static func exerciseStreamHangups(router: ControlRouter, request: ControlRequest) async -> Bool {
        let sequenceRegressed = Mutex(false)
        for _ in 0..<250 {
            let liveArrived = AsyncStream<Void>.makeStream()
            let lastSeq = Mutex<Int?>(nil)
            await router.streamEvents(
                request,
                emit: { line in
                    guard let frame = try? JSONValue.parse(Data(line.utf8)),
                          frame["type"] == "event",
                          let seq = frame["seq"]?.intValue else { return }
                    let regressed = lastSeq.withLock { previous -> Bool in
                        defer { previous = seq }
                        return previous.map { seq <= $0 } ?? false
                    }
                    if regressed { sequenceRegressed.withLock { $0 = true } }
                    liveArrived.continuation.yield()
                },
                hangup: {
                    var iterator = liveArrived.stream.makeAsyncIterator()
                    _ = await iterator.next()
                }
            )
        }
        return sequenceRegressed.withLock { $0 }
    }
}
