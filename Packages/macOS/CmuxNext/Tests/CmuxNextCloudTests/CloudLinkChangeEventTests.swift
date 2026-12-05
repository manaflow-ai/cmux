import CmuxNextCloud
import CmuxNextDaemon
import Foundation
import Testing

/// `CloudLinkChange(DaemonEvent)` runs on the main actor for every daemon side event (hang-watch 9d86377841:
/// re-encoding each `cmux/cloud` app server event's whole, deeply nested payload held the main thread past 2 s).
@Suite(.timeLimit(.minutes(1)))
struct CloudLinkChangeEventTests {
    private static func serverEvent(name: String, data: JSONValue) -> DaemonEvent {
        .unknown(name: AppServerEvent.eventName, payload: .object(["app": .string(CloudLinkKey.app), "name": .string(name), "data": data]))
    }

    /// A nested object `depth` levels deep, `width` members per level: a large Cloud payload.
    private static func nested(depth: Int, width: Int) -> JSONValue {
        guard depth > 0 else { return .string(String(repeating: "x", count: 32)) }
        let child = nested(depth: depth - 1, width: width)
        return .object(Dictionary(uniqueKeysWithValues: (0..<width).map { ("k\($0)", child) }))
    }

    @Test func aLinkChangeIsReadFromItsEvent() {
        let event = Self.serverEvent(name: CloudLinkChange.eventName, data: .object([
            "machine": .string("m-1"), "state": .string("down"), "generation": .number(7), "reason": .string("carrier lost"),
        ]))
        let change = CloudLinkChange(event)
        #expect(change?.key.machine == "m-1")
        #expect(change?.state == .down)
        #expect(change?.generation == 7)
        #expect(change?.reason == "carrier lost")
    }

    /// Another `cmux/cloud` event is refused by its name, before its payload is encoded: a payload that takes
    /// seconds to encode answers at once (before the fix this encoded the whole tree on the main actor).
    @Test func anotherCloudEventIsRefusedWithoutEncodingItsPayload() {
        let big = Self.serverEvent(name: "cmux.cloud.machines.changed", data: Self.nested(depth: 6, width: 8)) // 262,144 leaves
        let encodeCost = ContinuousClock().measure { _ = try? JSONEncoder().encode(Self.nested(depth: 6, width: 8)) }
        let started = ContinuousClock.now
        #expect(CloudLinkChange(big) == nil)
        let elapsed = ContinuousClock.now - started
        print("CloudLinkChangeEventTests: refuse \(elapsed), full encode \(encodeCost)")
        #expect(elapsed < .milliseconds(5), "refused in \(elapsed); encoding the payload costs \(encodeCost)")
    }
}
