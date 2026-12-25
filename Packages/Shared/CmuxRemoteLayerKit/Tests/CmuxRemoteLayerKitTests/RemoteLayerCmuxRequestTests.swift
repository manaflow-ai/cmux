import CmuxRemoteLayerWire
import Dispatch
import Foundation
import Testing
@testable import CmuxRemoteLayerKit

/// A helper asking for access and following cmux's events (``RemoteLayerCmux/requestAccess(_:)``,
/// ``RemoteLayerCmux/events(_:)``). Asking is all a helper can do: cmux alone states a level.
@MainActor @Suite("Asking cmux for access, and its events", .serialized)
struct RemoteLayerCmuxRequestTests {
    typealias Facts = RemoteLayerMessage.CmuxAccess
    typealias Change = RemoteLayerMessage.Access
    typealias Level = RemoteLayerMessage.AccessLevel
    static let noAccess = Level.none

    /// What a helper sent to cmux on its pane's connection.
    final class Sent {
        var messages: [RemoteLayerMessage] = []
    }

    /// A connected `RemoteLayerCmux` at `level`, and what it sends.
    static func connected(_ level: Level) -> (RemoteLayerCmux, Sent) {
        let cmux = RemoteLayerCmuxTests.make()
        let sent = Sent()
        cmux.connected { sent.messages.append($0) }
        cmux.apply(Facts(access: level))
        return (cmux, sent)
    }

    // MARK: requestAccess

    @Test("requestAccess sends accessRequest and returns the level cmux answers with")
    func requestResolvesOnTheAnswer() async throws {
        let (cmux, sent) = Self.connected(Self.noAccess)
        let asking = Task { @MainActor in await cmux.requestAccess(.control) }
        try await RemoteLayerListenerTests.until { sent.messages.count == 1 }
        #expect(sent.messages == [.accessRequest(RemoteLayerMessage.AccessRequest(id: 1, access: .control))])
        #expect(cmux.access == Self.noAccess)
        // An answer to another request is not this one's.
        cmux.apply(Change(access: Self.noAccess, request: 99, answer: "declined"))
        cmux.apply(Change(access: .control, socket: "/s", request: 1, answer: "granted"))
        let level = await asking.value
        #expect(level == Level.control)
        #expect(cmux.access == Level.control)
    }

    @Test("a declined request returns the level as it was")
    func declinedLeavesTheLevel() async throws {
        let (cmux, sent) = Self.connected(.see)
        let asking = Task { @MainActor in await cmux.requestAccess(.control) }
        try await RemoteLayerListenerTests.until { sent.messages.count == 1 }
        cmux.apply(Change(access: .see, socket: "/s", request: 1, answer: "declined"))
        let level = await asking.value
        #expect(level == Level.see)
    }

    @Test("with enough access already, without a pane, or with an older cmux, nothing is asked")
    func nothingToAsk() async throws {
        let (cmux, sent) = Self.connected(.control)
        let enough = await cmux.requestAccess(.see)
        #expect(enough == Level.control)
        let same = await cmux.requestAccess(.control)
        #expect(same == Level.control)
        cmux.disconnected()
        let closed = await cmux.requestAccess(.control)
        #expect(closed == Self.noAccess)
        // Connected to a cmux whose hello had no `cmux`.
        cmux.connected { sent.messages.append($0) }
        cmux.apply(nil as Facts?)
        let older = await cmux.requestAccess(.see)
        #expect(older == Self.noAccess)
        #expect(sent.messages.isEmpty)
    }

    @Test("a helper cannot give itself access: an unanswered request changes nothing")
    func unansweredChangesNothing() async throws {
        let (cmux, sent) = Self.connected(Self.noAccess)
        var changes = 0
        cmux.onAccess = { _ in changes += 1 }
        cmux.requestTimeout = .milliseconds(50)
        let level = await cmux.requestAccess(.control)
        #expect(level == Self.noAccess)
        #expect(cmux.access == Self.noAccess)
        #expect(changes == 0)
        let refused = await RemoteLayerCmuxTests.failure { _ = try await cmux.call("snapshot.get") }
        #expect(refused?.code == "helper_access")
        // The one message a helper sends about access asks, and carries only its id and the level asked for.
        #expect(sent.messages.count == 1)
        let only = try #require(sent.messages.first)
        let line = RemoteLayerFraming.encode(only)
        let object = try #require(try JSONSerialization.jsonObject(with: line.dropLast()) as? [String: Any])
        #expect(Set(object.keys) == ["t", "id", "access"])
        #expect(object["t"] as? String == "accessRequest")
        #expect(object["access"] as? String == "control")
    }

    @Test("a request still waiting when the pane closes returns no access")
    func closingEndsTheWait() async throws {
        let (cmux, sent) = Self.connected(.see)
        let asking = Task { @MainActor in await cmux.requestAccess(.control) }
        try await RemoteLayerListenerTests.until { sent.messages.count == 1 }
        cmux.disconnected()
        let level = await asking.value
        #expect(level == Self.noAccess)
    }

    @Test("a request ends when cmux gives that much another way, and when its task is cancelled")
    func otherEndsOfAWait() async throws {
        let (cmux, sent) = Self.connected(Self.noAccess)
        let asking = Task { @MainActor in await cmux.requestAccess(.see) }
        try await RemoteLayerListenerTests.until { sent.messages.count == 1 }
        // The person granted it from cmux's own UI: no `request` on the message.
        cmux.apply(Change(access: .control, socket: "/s"))
        let granted = await asking.value
        #expect(granted == Level.control)
        cmux.apply(Change(access: .see, socket: "/s"))
        let cancelled = Task { @MainActor in await cmux.requestAccess(.control) }
        try await RemoteLayerListenerTests.until { sent.messages.count == 2 }
        cancelled.cancel()
        let level = await cancelled.value
        #expect(level == Level.see)
    }

    // MARK: events

    /// Reads `stream` to its end: the events, and the error it ended with.
    static func drain(_ stream: AsyncThrowingStream<CmuxJSON, any Error>) async -> (events: [CmuxJSON], end: CmuxError?) {
        var events: [CmuxJSON] = []
        do {
            for try await event in stream { events.append(event) }
        } catch let error as CmuxError {
            return (events, error)
        } catch {
            Issue.record("ended with \(error), not a CmuxError")
        }
        return (events, nil)
    }

    @Test("events yields each event after the acknowledgement, and ends with closed when cmux hangs up")
    func eventsYieldUntilHangup() async throws {
        let socket = try FakeControlSocket { _ in [
            #"{"type":"ack","subscription_id":"s1","replay_count":0}"#,
            #"{"type":"event","seq":1,"name":"workspace.created","category":"workspace","payload":{"id":"w1"}}"#,
            #"{"type":"event","seq":2,"name":"tab.title","category":"tab","payload":{"title":"build"}}"#,
        ] }
        defer { socket.close() }
        let cmux = RemoteLayerCmuxTests.make()
        cmux.apply(Facts(access: .see, socket: socket.path))
        let (events, end) = await Self.drain(cmux.events(["workspace", "tab"]))
        let sequence = events.map { $0["seq"].intValue ?? 0 }
        #expect(sequence == [1, 2])
        #expect(events.first?["payload"]["id"].stringValue == "w1")
        #expect(end?.code == "closed")
        let requestLine = try #require(socket.requests.first)
        let request = try #require(CmuxJSON(json: Data(requestLine.utf8)))
        #expect(request["method"].stringValue == "events.stream")
        let params: CmuxJSON = ["categories": ["workspace", "tab"], "include_heartbeats": false]
        #expect(request["params"] == params)
        // Without categories the key is left out: cmux then sends every category the level may see.
        _ = await Self.drain(cmux.events())
        let secondLine = try #require(socket.requests.last)
        let second = try #require(CmuxJSON(json: Data(secondLine.utf8)))
        let all: CmuxJSON = ["include_heartbeats": false]
        #expect(second["params"] == all)
    }

    @Test("a refused stream ends with cmux's code, and without access nothing connects")
    func eventsRefused() async throws {
        let socket = try FakeControlSocket { _ in [#"{"id":1,"ok":false,"error":{"code":"helper_access","message":"events need see"}}"#] }
        defer { socket.close() }
        let cmux = RemoteLayerCmuxTests.make()
        cmux.apply(Facts(access: .see, socket: socket.path))
        let refused = await Self.drain(cmux.events())
        #expect(refused.events.isEmpty)
        #expect(refused.end == CmuxError(code: "helper_access", message: "events need see"))
        #expect(socket.connections == 1)
        cmux.apply(Change(access: Self.noAccess))
        let none = await Self.drain(cmux.events())
        #expect(none.end?.code == "helper_access")
        cmux.disconnected()
        let gone = await Self.drain(cmux.events())
        #expect(gone.end?.code == "unavailable")
        #expect(socket.connections == 1)
    }

    @Test("cancelling the reader closes the connection")
    func cancellingClosesTheStream() async throws {
        // cmux keeps the stream open: the fake answers only once the test lets it.
        let release = DispatchSemaphore(value: 0)
        let socket = try FakeControlSocket { _ in
            release.wait()
            return []
        }
        defer {
            release.signal()
            socket.close()
        }
        let cmux = RemoteLayerCmuxTests.make()
        cmux.apply(Facts(access: .see, socket: socket.path))
        let stream = cmux.events()
        let reading = Task { @MainActor in await Self.drain(stream) }
        try await RemoteLayerListenerTests.until { socket.connections == 1 }
        reading.cancel()
        let result = await reading.value
        #expect(result.events.isEmpty)
    }
}
