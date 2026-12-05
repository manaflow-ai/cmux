import Foundation
import os

/// Where every observability lane hands its records. The real uplink (disk outbox, batching,
/// upload, the Settings switch, the kill switch) replaces this body in its own PR; the call
/// every lane makes stays the same: ``submit(_:)``, from any thread, returns at once.
public protocol TelemetrySubmitting: Sendable {
    func submit(_ record: TelemetryRecord)
}

public final class TelemetryUplink: TelemetrySubmitting, Sendable {
    /// The process's uplink.
    public static let shared = TelemetryUplink()

    // lint:allow lock - submit() is synchronous from any thread; the region only appends to a
    // bounded array, never I/O.
    private let held = OSAllocatedUnfairLock(initialState: [TelemetryRecord]())
    /// Records kept in memory until the uplink body exists (and by tests).
    public static let memoryLimit = 500

    public init() {}

    /// A short code the person can read to support (Settings → Help → Diagnostics): the first
    /// eight characters of the install id, upper case, as `ABCD-1234`. Empty until the uplink body
    /// persists an install id.
    public var diagnosticCode: String { "" }

    /// Accepts one record. Returns at once; never throws, never blocks on I/O.
    public func submit(_ record: TelemetryRecord) {
        held.withLock { records in
            records.append(record)
            if records.count > Self.memoryLimit { records.removeFirst(records.count - Self.memoryLimit) }
        }
    }

    /// The records accepted and not yet taken (tests, and the uplink body while it is built).
    public func drain() -> [TelemetryRecord] {
        held.withLock { records in
            defer { records = [] }
            return records
        }
    }
}
