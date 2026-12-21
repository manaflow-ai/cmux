import Foundation
#if canImport(JavaScriptCore)
import JavaScriptCore
#endif

public enum WidgetRunError: Error, Equatable, Sendable, LocalizedError {
    case unavailable
    case sourceTooLarge
    case script(String)
    case timedOut
    case badTree(String)
    case tooLarge(String)
    case disabled(String)

    public var errorDescription: String? {
        switch self {
        case .unavailable: "JavaScript isn't available on this platform."
        case .sourceTooLarge: "The script is larger than 64 KB."
        case .script(let message): message
        case .timedOut: "The script ran longer than \(WidgetLimits.runDeadline) seconds and was stopped."
        case .badTree(let message): message
        case .tooLarge(let message): message
        case .disabled(let reason): reason
        }
    }
}

/// What a render returns: the tree to draw, the state to keep, the `cmux.ask` prompts that
/// need an answer, and what the script logged.
public struct WidgetRenderOutput: Sendable, Hashable {
    public var tree: WidgetNode
    public var state: WidgetValue
    public var asks: [WidgetAskRequest]
    public var logs: [String]
}

/// The environment a script's `render(ctx)` sees.
public struct WidgetRenderContext: Sendable, Hashable {
    public var family: AgentWidgetFamily
    public var now: Date
    public var colorScheme: String

    public init(family: AgentWidgetFamily, now: Date = Date(), colorScheme: String = "unspecified") {
        self.family = family
        self.now = now
        self.colorScheme = colorScheme
    }

    var json: String {
        let size = family.size
        let object: [String: Any] = [
            "family": family.rawValue,
            "width": size.width,
            "height": size.height,
            "accessory": family.isAccessory,
            "now": now.timeIntervalSince1970 * 1000,
            "colorScheme": colorScheme,
        ]
        let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self)
    }
}

/// Runs widget scripts in JavaScriptCore. Each run gets a fresh `JSContext` holding only the
/// language built-ins, the prelude (``WidgetPrelude``), the snapshot and the widget's state as
/// JSON. No native function is bridged in, so a script cannot reach the network, files,
/// timers or the app. Runs happen on their own thread with a deadline: JavaScriptCore has no
/// public way to stop a running script, so one that overruns is abandoned, reported as
/// ``WidgetRunError/timedOut``, and its widget is disabled until edited.
public enum WidgetRuntime {
    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    public static func render(
        _ spec: AgentWidgetSpec,
        snapshot: CmuxWidgetSnapshot,
        context: WidgetRenderContext
    ) -> Result<WidgetRenderOutput, WidgetRunError> {
        if let reason = spec.disabledReason { return .failure(.disabled(reason)) }
        let call = "(\(WidgetPrelude.renderCall))(\(context.json))"
        return run(source: spec.source, snapshot: snapshot, state: spec.state, call: call).flatMap { object in
            decodeRender(object, widgetID: spec.id)
        }
    }

    /// Runs the script's `onAction(action, value, ctx)` and returns the state it leaves.
    public static func perform(
        action: String,
        value: String?,
        spec: AgentWidgetSpec,
        snapshot: CmuxWidgetSnapshot,
        context: WidgetRenderContext
    ) -> Result<WidgetValue, WidgetRunError> {
        if let reason = spec.disabledReason { return .failure(.disabled(reason)) }
        let valueJSON = value.flatMap { try? String(decoding: JSONEncoder().encode($0), as: UTF8.self) } ?? "null"
        let actionJSON = String(decoding: (try? JSONEncoder().encode(action)) ?? Data("\"\"".utf8), as: UTF8.self)
        let call = "(\(WidgetPrelude.actionCall))(\(actionJSON), \(valueJSON), \(context.json))"
        return run(source: spec.source, snapshot: snapshot, state: spec.state, call: call).flatMap { object in
            let state = object["state"] ?? .object([:])
            guard stateSize(state) <= WidgetLimits.maxStateBytes else {
                return .failure(.tooLarge("The widget's saved state is over 16 KB."))
            }
            return .success(state)
        }
    }

    private static func decodeRender(_ object: [String: WidgetValue], widgetID: String) -> Result<WidgetRenderOutput, WidgetRunError> {
        guard let treeValue = object["tree"] else { return .failure(.badTree("render(ctx) returned nothing.")) }
        let tree: WidgetNode
        do {
            let data = try JSONEncoder().encode(treeValue)
            tree = try JSONDecoder().decode(WidgetNode.self, from: data).sanitized()
        } catch let error as WidgetRunError {
            return .failure(error)
        } catch {
            return .failure(.badTree("render(ctx) returned something that isn't a ui component."))
        }
        let state = object["state"] ?? .object([:])
        guard stateSize(state) <= WidgetLimits.maxStateBytes else {
            return .failure(.tooLarge("The widget's saved state is over 16 KB."))
        }
        let asks = (object["asks"]?.array ?? []).prefix(WidgetLimits.maxAsks).compactMap { ask -> WidgetAskRequest? in
            guard let prompt = ask.object?["prompt"]?.string, !prompt.isEmpty else { return nil }
            let age = Int(ask.object?["maxAgeMinutes"]?.number ?? 60)
            return WidgetAskRequest(prompt: prompt, maxAgeMinutes: age, widgetID: widgetID)
        }
        let logs = (object["logs"]?.array ?? []).compactMap(\.string)
        return .success(WidgetRenderOutput(tree: tree, state: state, asks: Array(asks), logs: logs))
    }

    private static func stateSize(_ state: WidgetValue) -> Int {
        (try? JSONEncoder().encode(state).count) ?? Int.max
    }

    private static func run(
        source: String,
        snapshot: CmuxWidgetSnapshot,
        state: WidgetValue,
        call: String
    ) -> Result<[String: WidgetValue], WidgetRunError> {
        guard source.utf8.count <= WidgetLimits.maxSourceBytes else { return .failure(.sourceTooLarge) }
        #if canImport(JavaScriptCore)
        let snapshotJSON = String(decoding: (try? encoder.encode(snapshot)) ?? Data("{}".utf8), as: UTF8.self)
        let stateJSON = String(decoding: (try? encoder.encode(state)) ?? Data("{}".utf8), as: UTF8.self)
        let box = ResultBox()
        let done = DispatchSemaphore(value: 0)
        let thread = Thread {
            box.set(evaluate(source: source, snapshotJSON: snapshotJSON, stateJSON: stateJSON, call: call))
            done.signal()
        }
        thread.name = "cmux.widget.js"
        thread.stackSize = 4 << 20
        thread.start()
        guard done.wait(timeout: .now() + WidgetLimits.runDeadline) == .success else {
            return .failure(.timedOut)
        }
        return box.get() ?? .failure(.timedOut)
        #else
        return .failure(.unavailable)
        #endif
    }

    #if canImport(JavaScriptCore)
    private static func evaluate(source: String, snapshotJSON: String, stateJSON: String, call: String) -> Result<[String: WidgetValue], WidgetRunError> {
        guard let context = JSContext() else { return .failure(.unavailable) }
        var thrown: String?
        context.exceptionHandler = { _, exception in
            guard thrown == nil else { return }
            let message = exception?.toString() ?? "Unknown error"
            let line = exception?.objectForKeyedSubscript("line")?.toInt32() ?? 0
            thrown = line > 0 ? "\(message) (line \(line))" : message
        }
        context.setObject(snapshotJSON, forKeyedSubscript: "__cmuxSnapshot" as NSString)
        context.setObject(stateJSON, forKeyedSubscript: "__cmuxState" as NSString)
        context.evaluateScript(WidgetPrelude.source, withSourceURL: URL(string: "cmux://widget/prelude.js"))
        if let thrown { return .failure(.script("Prelude: \(thrown)")) }
        context.evaluateScript(source, withSourceURL: URL(string: "cmux://widget/widget.js"))
        if let thrown { return .failure(.script(thrown)) }
        let result = context.evaluateScript(call)
        if let thrown { return .failure(.script(thrown)) }
        guard let json = result?.toString(), let data = json.data(using: .utf8),
              let value = try? JSONDecoder().decode(WidgetValue.self, from: data),
              let object = value.object
        else {
            return .failure(.badTree("render(ctx) returned something that isn't a ui component."))
        }
        return .success(object)
    }
    #endif
}

private final class ResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Result<[String: WidgetValue], WidgetRunError>?

    func set(_ value: Result<[String: WidgetValue], WidgetRunError>) {
        lock.lock(); defer { lock.unlock() }
        self.value = value
    }

    func get() -> Result<[String: WidgetValue], WidgetRunError>? {
        lock.lock(); defer { lock.unlock() }
        return value
    }
}
