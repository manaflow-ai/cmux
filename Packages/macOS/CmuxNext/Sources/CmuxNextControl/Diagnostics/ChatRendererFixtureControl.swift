import CmuxNextSettings

@MainActor
public struct ChatRendererFixtureControl {
    public init() {}
    public static let name = "perf.drive.chat_renderer"

    public struct Target {
        public let browser: Int
        public let document: Int
        public let isolate: @MainActor () -> Bool

        public init(browser: Int, document: Int, isolate: @escaping @MainActor () -> Bool) {
            self.browser = browser
            self.document = document
            self.isolate = isolate
        }
    }

    public typealias Lookup = @MainActor (_ tab: String, _ session: String) -> Target?

    public static func method(gate: PerfProbeGate, lookup: @escaping Lookup) -> ControlMethod {
        .mainActor(name) { call in .value(try run(call.params, enabled: gate.isEnabled, lookup: lookup)) }
    }

    public static func run(_ params: [String: JSONValue], enabled: Bool, lookup: @escaping Lookup) throws -> JSONValue {
        guard enabled else { throw ControlError(code: PerfProbes.disabledCode, message: "Performance probes are off") }
        guard let tab = params["tab"]?.stringValue, !tab.isEmpty,
              let session = params["session"]?.stringValue, !session.isEmpty,
              let action = params["action"]?.stringValue, action == "state" || action == "isolate" else {
            throw ControlError.invalidParams("Expected tab, session, and action state or isolate")
        }
        guard let target = lookup(tab, session) else {
            throw ControlError(code: "unavailable", message: "The local chat has no loaded Chromium document")
        }
        var result = ["browser": JSONValue(target.browser), "document": JSONValue(target.document)]
        if action == "isolate" {
            guard params["browser"]?.intValue == target.browser, params["document"]?.intValue == target.document else {
                throw ControlError(code: "stale_document", message: "The chat browser or document changed before isolation")
            }
            guard target.isolate() else {
                throw ControlError(code: "unavailable", message: "The isolated reload did not start")
            }
            result["accepted"] = .bool(true)
        }
        return .object(result)
    }
}
