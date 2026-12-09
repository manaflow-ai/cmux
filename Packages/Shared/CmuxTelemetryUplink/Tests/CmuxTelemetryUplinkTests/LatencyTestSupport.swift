import Foundation
import os
@testable import CmuxTelemetryUplink

/// A scripted monotonic clock: tests move it, nothing else does.
final class ScriptedClock: Sendable {
    private let seconds = OSAllocatedUnfairLock(initialState: 1_000.0)

    func now() -> TimeInterval { seconds.withLock { $0 } }
    func advance(_ by: TimeInterval) { seconds.withLock { $0 += by } }

    func foregroundClock(startsInForeground: Bool = true) -> ForegroundClock {
        ForegroundClock(now: { [self] in now() }, startsInForeground: startsInForeground)
    }
}

/// Collects what a recorder or tracker submits.
final class Sink: Sendable {
    private let held = OSAllocatedUnfairLock(initialState: [TelemetryRecord]())
    var records: [TelemetryRecord] { held.withLock { $0 } }
    var submit: @Sendable (TelemetryRecord) -> Void { { [self] record in held.withLock { $0.append(record) } } }
    func take() -> [TelemetryRecord] {
        held.withLock { records in
            let taken = records
            records = []
            return taken
        }
    }
}

extension TelemetryRecord {
    func code(_ key: String) -> String? {
        if case .code(let value)? = fields[key] { return value }
        return nil
    }
    func number(_ key: String) -> Double? {
        if case .number(let value)? = fields[key] { return value }
        return nil
    }
    func flag(_ key: String) -> Bool? {
        if case .flag(let value)? = fields[key] { return value }
        return nil
    }
    func histogram(_ key: String) -> LogHistogram? {
        if case .histogram(let value)? = fields[key] { return value }
        return nil
    }
}

/// The field catalogs under `cmux-next-ios/contract/telemetry`.
struct Catalog {
    struct Field: Decodable {
        var type: String
        var values: [String]?
    }
    var fields: [String: Field]

    static func load(_ kind: String, file: StaticString = #filePath) throws -> Catalog {
        // .../Packages/Shared/CmuxTelemetryUplink/Tests/CmuxTelemetryUplinkTests/<file>
        var url = URL(fileURLWithPath: "\(file)")
        for _ in 0..<6 { url.deleteLastPathComponent() }
        url.append(path: "cmux-next-ios/contract/telemetry/\(kind).json")
        struct File: Decodable { var fields: [String: Field] }
        return Catalog(fields: try JSONDecoder().decode(File.self, from: Data(contentsOf: url)).fields)
    }

    /// Why `record` does not fit the catalog: an unknown key, a code outside the listed values, a
    /// value of the wrong type. Empty when it fits.
    func violations(_ record: TelemetryRecord) -> [String] {
        var found: [String] = []
        for (key, value) in record.fields {
            guard let field = fields[key] else {
                found.append("unknown key \(key)")
                continue
            }
            switch (field.type, value) {
            case ("code", .code(let code)):
                if let allowed = field.values, !allowed.contains(code) { found.append("\(key)=\(code) not in \(allowed)") }
            case ("number", .number), ("flag", .flag), ("histogram", .histogram):
                break
            default:
                found.append("\(key) has the wrong type for \(field.type)")
            }
        }
        return found
    }
}
