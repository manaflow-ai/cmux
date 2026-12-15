import Foundation

/// A JSON value as a widget script returns it: the props of a ``WidgetNode`` and the
/// script's saved state. Only what JSON can carry, so nothing a script returns can reach
/// native code except through the renderer's fixed component list.
public enum WidgetValue: Codable, Sendable, Hashable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case array([WidgetValue])
    case object([String: WidgetValue])
    case null

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([WidgetValue].self) {
            self = .array(value)
        } else {
            self = .object(try container.decode([String: WidgetValue].self))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .bool(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        case .null: try container.encodeNil()
        }
    }

    public var string: String? {
        switch self {
        case .string(let value): return value
        case .number(let value):
            return value.rounded() == value && abs(value) < 1e15 ? String(Int64(value)) : String(value)
        case .bool(let value): return value ? "true" : "false"
        default: return nil
        }
    }

    public var number: Double? {
        switch self {
        case .number(let value): return value.isFinite ? value : nil
        case .string(let value): return Double(value)
        case .bool(let value): return value ? 1 : 0
        default: return nil
        }
    }

    public var bool: Bool? {
        switch self {
        case .bool(let value): return value
        case .number(let value): return value != 0
        case .string(let value): return value == "true"
        default: return nil
        }
    }

    public var array: [WidgetValue]? {
        if case .array(let value) = self { return value }
        return nil
    }

    public var object: [String: WidgetValue]? {
        if case .object(let value) = self { return value }
        return nil
    }
}

/// One component in a widget's tree: a type from the fixed library (``WidgetComponent``),
/// its props, and its children. The renderer draws only the types it knows; anything else
/// is dropped, so a script can never name a view or call into the app.
public struct WidgetNode: Codable, Sendable, Hashable {
    public var type: String
    public var props: [String: WidgetValue]
    public var children: [WidgetNode]

    public init(type: String, props: [String: WidgetValue] = [:], children: [WidgetNode] = []) {
        self.type = type
        self.props = props
        self.children = children
    }

    enum CodingKeys: String, CodingKey { case type, props, children }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        type = try container.decode(String.self, forKey: .type)
        props = try container.decodeIfPresent([String: WidgetValue].self, forKey: .props) ?? [:]
        children = try container.decodeIfPresent([WidgetNode].self, forKey: .children) ?? []
    }

    public subscript(_ key: String) -> WidgetValue? { props[key] }

    public func string(_ key: String) -> String? { props[key]?.string }
    public func number(_ key: String) -> Double? { props[key]?.number }
    public func bool(_ key: String) -> Bool? { props[key]?.bool }

    /// Every node in the tree, this one first.
    public var nodeCount: Int { 1 + children.reduce(0) { $0 + $1.nodeCount } }

    public var depth: Int { 1 + (children.map(\.depth).max() ?? 0) }
}

/// The component library a widget script can compose from. The agent's authoring guide
/// (``WidgetAuthoringGuide``) documents each one; the renderer (``WidgetNodeView``) draws them.
public enum WidgetComponent: String, CaseIterable, Sendable {
    // Layout
    case root, vstack, hstack, zstack, spacer, divider, frame
    // Content
    case text, symbol, stat, gauge, progress, badge, dot, row, sparkline, bars, digits, timer, empty
    // Controls (App Intent-backed in the widget, live in the app's preview)
    case button, toggle, link
}

/// Hard limits on what a script may return, so a runaway or hostile script draws an error
/// card instead of exhausting the widget extension's memory.
public enum WidgetLimits {
    public static let maxSourceBytes = 64 * 1024
    public static let maxNodes = 240
    public static let maxDepth = 14
    public static let maxStringLength = 600
    public static let maxStateBytes = 16 * 1024
    public static let maxAsks = 4
    public static let runDeadline: TimeInterval = 1.5
}

extension WidgetNode {
    /// Checks the tree against ``WidgetLimits`` and trims long strings. Unknown component
    /// types are dropped here, not at draw time, so a preview and the widget agree.
    public func sanitized() throws -> WidgetNode {
        guard nodeCount <= WidgetLimits.maxNodes else {
            throw WidgetRunError.tooLarge("The widget has \(nodeCount) components; the limit is \(WidgetLimits.maxNodes).")
        }
        guard depth <= WidgetLimits.maxDepth else {
            throw WidgetRunError.tooLarge("The widget nests \(depth) levels deep; the limit is \(WidgetLimits.maxDepth).")
        }
        return trimmed()
    }

    private func trimmed() -> WidgetNode {
        var copy = self
        copy.props = props.mapValues { $0.trimmedStrings() }
        copy.children = children
            .filter { WidgetComponent(rawValue: $0.type) != nil }
            .map { $0.trimmed() }
        return copy
    }
}

extension WidgetValue {
    fileprivate func trimmedStrings() -> WidgetValue {
        switch self {
        case .string(let value) where value.count > WidgetLimits.maxStringLength:
            return .string(String(value.prefix(WidgetLimits.maxStringLength)) + "…")
        case .array(let values): return .array(values.map { $0.trimmedStrings() })
        case .object(let values): return .object(values.mapValues { $0.trimmedStrings() })
        default: return self
        }
    }
}
