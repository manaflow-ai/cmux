import CmuxNextSettings
@testable import CmuxNextPages
import Foundation

/// A page provider that answers the Settings page's first reads and records every op and stream.
@MainActor
final class RecordingPageProvider: PageProvider {
    var ops: [String] = []
    var streams: [String] = []
    var onRecord: (() -> Void)?
    /// What the page listens with for `cmux.settings.changed` (``announce(revision:)``).
    private var changed: [@MainActor (JSONValue) -> Void] = []

    func call(_ op: String, params: JSONValue, context: PageCallContext) async throws -> JSONValue {
        ops.append(op)
        onRecord?()
        switch op {
        case "cmux.settings.list":
            return [["key": "test.row", "value": .null, "default": .null, "customized": false, "managed": .null]]
        case "cmux.settings.snapshot":
            return ["revision": 1, "schema_hash": "", "effective": .object([:]), "managed": .object([:]), "diagnostics": .array([])]
        default: return .object([:])
        }
    }

    func subscribe(_ stream: String, filter: JSONValue, context: PageCallContext,
                   onEvent: @escaping @MainActor (JSONValue) -> Void) async throws -> PageSubscription {
        streams.append(stream)
        if stream == "cmux.settings.changed" { changed.append(onEvent) }
        onRecord?()
        return PageSubscription {}
    }

    /// Tells the page that another writer changed `test.row`, as the settings owner does: the page reads again.
    func announce(revision: Int) {
        let event: JSONValue = ["revision": JSONValue(revision), "keys": ["test.row"]]
        changed.forEach { $0(event) }
    }

    var readAndListened: Bool {
        ops.contains("cmux.settings.list") && ops.contains("cmux.settings.snapshot")
            && streams.contains("cmux.settings.changed")
    }
}
