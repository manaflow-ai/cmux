public import CmuxNextSettings
import Darwin
import Foundation
import CmuxNextCompat

/// The app's event log for `events.stream` (the old app's `cmux-events`
/// protocol, v1): numbered events retained in memory (bounded), replayed
/// after a cursor, then streamed live. Launch tooling waits on it, e.g. the
/// iOS dogfood launcher's `mobile.rpc.ready`.
///
/// Bounded (architecture.md 5a): `retainLimit` events kept for replay;
/// each subscriber buffers at most `subscriberBuffer` events and drops the
/// oldest beyond that.
public final class ControlEventBus: Sendable {
    public static let protocolName = "cmux-events"
    public static let protocolVersion = 1
    public static let heartbeatIntervalSeconds = 15

    public let bootID = UUID().uuidString.lowercased()
    let retainLimit: Int
    let subscriberBuffer: Int
    private let state = Mutex(State())

    struct RetainedEvent {
        var sequence: Int64
        var name: String
        var category: String
        var json: JSONValue
    }

    struct State {
        var nextSequence: Int64 = 1
        var retained: [RetainedEvent?] = []
        var retainedHead: Int = 0
        var retainedCount: Int = 0
        var subscribers: [UUID: Subscriber] = [:]

        mutating func append(_ event: RetainedEvent, limit: Int) {
            guard limit > 0 else { return }
            if retained.count < limit {
                retained.append(event)
                retainedCount += 1
            } else {
                let writeIndex = (retainedHead + retainedCount) % limit
                if writeIndex >= 0, writeIndex < retained.count {
                    retained.replaceSubrange(writeIndex..<(writeIndex + 1), with: CollectionOfOne(event))
                }
                if retainedCount < limit {
                    retainedCount += 1
                } else {
                    retainedHead = (retainedHead + 1) % limit
                }
            }
        }

        var oldestSequence: Int64? {
            guard retainedCount > 0 else { return nil }
            return retained[checked: retainedHead]??.sequence
        }

        func retainedEvent(atOffset offset: Int) -> RetainedEvent? {
            guard offset >= 0, offset < retainedCount, !retained.isEmpty else { return nil }
            return retained[checked: (retainedHead + offset) % retained.count] ?? nil
        }
    }

    struct Subscriber {
        var names: Set<String>
        var categories: Set<String>
        var continuation: AsyncStream<JSONValue>.Continuation
    }

    /// One subscription: the ack frame, retained events after the cursor,
    /// then live events until `cancel()`.
    public struct Subscription: Sendable {
        public let ack: JSONValue
        public let replay: [JSONValue]
        public let events: AsyncStream<JSONValue>
        let bus: ControlEventBus
        let id: UUID

        public func cancel() { bus.unsubscribe(id) }
    }

    public init(retainLimit: Int = 512, subscriberBuffer: Int = 256) {
        self.retainLimit = retainLimit
        self.subscriberBuffer = subscriberBuffer
    }

    public var latestSequence: Int64 { state.withLock { $0.nextSequence - 1 } }

    /// Appends one event and delivers it to matching subscribers.
    @discardableResult
    public func publish(name: String, category: String, source: String, payload: [String: JSONValue]) -> Int64 {
        state.withLock { state in
            let sequence = state.nextSequence
            state.nextSequence += 1
            let event: JSONValue = .object([
                "type": "event", "protocol": .string(Self.protocolName), "version": JSONValue(Self.protocolVersion),
                "boot_id": .string(bootID), "seq": JSONValue(Int(clamping: sequence)), "id": .string("\(bootID)-\(sequence)"),
                "name": .string(name), "category": .string(category), "source": .string(source),
                "occurred_at": .string(Self.timestamp()), "workspace_id": .null, "surface_id": .null, "pane_id": .null,
                "window_id": .null, "payload": .object(payload),
            ])
            state.append(RetainedEvent(sequence: sequence, name: name, category: category, json: event), limit: retainLimit)
            for subscriber in state.subscribers.values where Self.matches(name: name, category: category, names: subscriber.names, categories: subscriber.categories) {
                subscriber.continuation.yield(event)
            }
            return sequence
        }
    }

    /// Subscribes to events after `afterSequence` (nil: live only).
    public func subscribe(after afterSequence: Int64?, names: Set<String>, categories: Set<String>) -> Subscription {
        let (stream, continuation) = AsyncStream<JSONValue>.makeStream(bufferingPolicy: .bufferingNewest(subscriberBuffer))
        let id = UUID()
        let (ack, replay) = state.withLock { state -> (JSONValue, [JSONValue]) in
            let latest = state.nextSequence - 1
            let oldest = state.oldestSequence ?? state.nextSequence
            let after = afterSequence ?? latest
            var replay: [JSONValue] = []
            if state.retainedCount > 0, after < latest {
                let startOffset = after < oldest ? 0 : Int(clamping: after - oldest + 1)
                if startOffset < state.retainedCount {
                    replay.reserveCapacity(state.retainedCount - startOffset)
                    for offset in startOffset..<state.retainedCount {
                        if let entry = state.retainedEvent(atOffset: offset),
                           entry.sequence > after,
                           Self.matches(name: entry.name, category: entry.category, names: names, categories: categories) {
                            replay.append(entry.json)
                        }
                    }
                }
            }
            var gap: String?
            if let afterSequence, state.retainedCount > 0, afterSequence < oldest - 1 { gap = "requested sequence is older than the retained event log" }
            if let afterSequence, afterSequence > latest { gap = "requested sequence is newer than this cmux process; cmux probably restarted" }
            state.subscribers[id] = Subscriber(names: names, categories: categories, continuation: continuation)
            var resume: [String: JSONValue] = [
                "after_seq": afterSequence.map { JSONValue(Int(clamping: $0)) } ?? .null, "requested_after_seq": JSONValue(Int(clamping: after)),
                "oldest_seq": JSONValue(Int(clamping: oldest)), "latest_seq": JSONValue(Int(clamping: latest)), "next_seq": JSONValue(Int(clamping: latest + 1)),
                "gap": .bool(gap != nil), "restore_gap": false,
            ]
            if let gap { resume["gap_reason"] = .string(gap) }
            let sortedNames: [JSONValue] = names.isEmpty ? [] : names.sorted().map(JSONValue.string)
            let sortedCategories: [JSONValue] = categories.isEmpty ? [] : categories.sorted().map(JSONValue.string)
            let ack: JSONValue = .object([
                "type": "ack", "protocol": .string(Self.protocolName), "version": JSONValue(Self.protocolVersion),
                "boot_id": .string(bootID), "subscription_id": .string(id.uuidString),
                "heartbeat_interval_seconds": JSONValue(Self.heartbeatIntervalSeconds), "replay_count": JSONValue(replay.count),
                "resume": .object(resume),
                "filters": ["names": .array(sortedNames), "categories": .array(sortedCategories)],
            ])
            return (ack, replay)
        }
        continuation.onTermination = { [weak self] _ in self?.unsubscribe(id) }
        return Subscription(ack: ack, replay: replay, events: stream, bus: self, id: id)
    }

    func heartbeat(subscription: Subscription) -> JSONValue {
        .object([
            "type": "heartbeat", "protocol": .string(Self.protocolName), "version": JSONValue(Self.protocolVersion),
            "boot_id": .string(bootID), "subscription_id": .string(subscription.id.uuidString),
            "latest_seq": JSONValue(Int(clamping: latestSequence)), "occurred_at": .string(Self.timestamp()),
        ])
    }

    func unsubscribe(_ id: UUID) {
        let subscriber = state.withLock { $0.subscribers.removeValue(forKey: id) }
        subscriber?.continuation.finish()
    }

    static func matches(_ event: JSONValue, _ names: Set<String>, _ categories: Set<String>) -> Bool {
        matches(name: event["name"]?.stringValue ?? "", category: event["category"]?.stringValue ?? "", names: names, categories: categories)
    }

    static func matches(name: String, category: String, names: Set<String>, categories: Set<String>) -> Bool {
        if !names.isEmpty, !names.contains(name) { return false }
        if !categories.isEmpty, !categories.contains(category) { return false }
        return true
    }

    static func timestamp() -> String {
        var tv = timeval()
        gettimeofday(&tv, nil)
        return timestamp(epochSeconds: Int64(clamping: tv.tv_sec), milliseconds: Int(clamping: tv.tv_usec / 1_000))
    }

    static func timestamp(for date: Date) -> String {
        let interval = date.timeIntervalSince1970
        guard interval.isFinite else {
            return date.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: true))
        }
        let floored = floor(interval)
        guard let sec = Int64(exactly: floored) else {
            return date.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: true))
        }
        let ms = min(999, max(0, Int(clamping: Int64(exactly: floor((interval - floored) * 1_000.0)) ?? 0)))
        return timestamp(epochSeconds: sec, milliseconds: ms)
    }

    static func timestamp(epochSeconds: Int64, milliseconds: Int) -> String {
        var sec = time_t(clamping: epochSeconds)
        var utc = tm()
        guard gmtime_r(&sec, &utc) != nil else {
            return Date(timeIntervalSince1970: Double(epochSeconds) + Double(milliseconds) / 1_000.0)
                .formatted(.iso8601.year().month().day().time(includingFractionalSeconds: true))
        }
        let year = Int(clamping: utc.tm_year) + 1900
        let month = Int(clamping: utc.tm_mon) + 1
        let day = Int(clamping: utc.tm_mday)
        let hour = Int(clamping: utc.tm_hour)
        let minute = Int(clamping: utc.tm_min)
        let second = Int(clamping: utc.tm_sec)
        guard year >= 0, year <= 9999 else {
            return Date(timeIntervalSince1970: Double(epochSeconds) + Double(milliseconds) / 1_000.0)
                .formatted(.iso8601.year().month().day().time(includingFractionalSeconds: true))
        }
        let ms = min(999, max(0, milliseconds))
        var buf: [UInt8] = []
        buf.reserveCapacity(23)
        buf.append(UInt8(truncatingIfNeeded: 0x30 + (year / 1000) % 10))
        buf.append(UInt8(truncatingIfNeeded: 0x30 + (year / 100) % 10))
        buf.append(UInt8(truncatingIfNeeded: 0x30 + (year / 10) % 10))
        buf.append(UInt8(truncatingIfNeeded: 0x30 + year % 10))
        buf.append(0x2D)
        buf.append(UInt8(truncatingIfNeeded: 0x30 + month / 10))
        buf.append(UInt8(truncatingIfNeeded: 0x30 + month % 10))
        buf.append(0x2D)
        buf.append(UInt8(truncatingIfNeeded: 0x30 + day / 10))
        buf.append(UInt8(truncatingIfNeeded: 0x30 + day % 10))
        buf.append(0x54)
        buf.append(UInt8(truncatingIfNeeded: 0x30 + hour / 10))
        buf.append(UInt8(truncatingIfNeeded: 0x30 + hour % 10))
        buf.append(0x3A)
        buf.append(UInt8(truncatingIfNeeded: 0x30 + minute / 10))
        buf.append(UInt8(truncatingIfNeeded: 0x30 + minute % 10))
        buf.append(0x3A)
        buf.append(UInt8(truncatingIfNeeded: 0x30 + second / 10))
        buf.append(UInt8(truncatingIfNeeded: 0x30 + second % 10))
        buf.append(0x2E)
        buf.append(UInt8(truncatingIfNeeded: 0x30 + ms / 100))
        buf.append(UInt8(truncatingIfNeeded: 0x30 + (ms / 10) % 10))
        buf.append(UInt8(truncatingIfNeeded: 0x30 + ms % 10))
        return String(decoding: buf, as: UTF8.self)
    }
}
