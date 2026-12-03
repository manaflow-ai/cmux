import CoreGraphics
import Foundation

/// One node of a `uiautomator dump`, reduced to what agents act on.
public struct AndroidUIElement: Sendable, Equatable {
    public var index: Int
    public var depth: Int
    public var text: String
    public var contentDescription: String
    public var resourceID: String
    public var className: String
    public var packageName: String
    public var isClickable: Bool
    public var isEnabled: Bool
    public var isFocused: Bool
    public var isScrollable: Bool
    public var bounds: CGRect

    public var center: CGPoint { CGPoint(x: bounds.midX.rounded(.down), y: bounds.midY.rounded(.down)) }

    /// Visible label: text, else content description.
    public var label: String { text.isEmpty ? contentDescription : text }

    /// Short resource id without the package prefix (`com.app:id/search` → `search`).
    public var shortResourceID: String {
        resourceID.split(separator: "/").last.map(String.init) ?? resourceID
    }

    /// Whether the element is worth listing in the compact view.
    public var isInteresting: Bool {
        !label.isEmpty || isClickable || isScrollable || !resourceID.isEmpty
    }

    public func compactLine() -> String {
        var parts: [String] = []
        // Any line break (\n, \r, \r\n, U+2028…) would split or overwrite the element's line.
        if !label.isEmpty { parts.append("\"\(label.split(whereSeparator: \.isNewline).joined(separator: " "))\"") }
        let kind = className.split(separator: ".").last.map(String.init) ?? className
        parts.append(kind)
        if !resourceID.isEmpty { parts.append("id=\(shortResourceID)") }
        var flags: [String] = []
        if isClickable { flags.append("clickable") }
        if isScrollable { flags.append("scrollable") }
        if isFocused { flags.append("focused") }
        if !isEnabled { flags.append("disabled") }
        if !flags.isEmpty { parts.append("[\(flags.joined(separator: ","))]") }
        parts.append("center=\(Int(center.x)),\(Int(center.y))")
        parts.append("bounds=\(Int(bounds.minX)),\(Int(bounds.minY)),\(Int(bounds.maxX)),\(Int(bounds.maxY))")
        return String(repeating: "  ", count: min(depth, 12)) + parts.joined(separator: " ")
    }

    public var dictionary: [String: Any] {
        [
            "index": index,
            "text": text,
            "content_desc": contentDescription,
            "resource_id": resourceID,
            "class": className,
            "package": packageName,
            "clickable": isClickable,
            "enabled": isEnabled,
            "focused": isFocused,
            "scrollable": isScrollable,
            "center": ["x": Int(center.x), "y": Int(center.y)],
            "bounds": ["left": Int(bounds.minX), "top": Int(bounds.minY), "right": Int(bounds.maxX), "bottom": Int(bounds.maxY)],
        ]
    }
}

/// A parsed `uiautomator dump`.
public struct AndroidUIHierarchy: Sendable {
    public var elements: [AndroidUIElement]

    public init(elements: [AndroidUIElement]) {
        self.elements = elements
    }

    public init(xml: String) throws {
        let delegate = HierarchyParserDelegate()
        let parser = XMLParser(data: Data(xml.utf8))
        parser.delegate = delegate
        guard parser.parse() else {
            throw parser.parserError ?? CocoaError(.coderReadCorrupt)
        }
        elements = delegate.elements
    }

    /// One line per interesting element, indented by depth.
    public func compactDescription() -> String {
        elements.filter(\.isInteresting).map { $0.compactLine() }.joined(separator: "\n")
    }

    /// The deepest element containing `point`, preferring clickable ones (what a tap would hit).
    public func element(at point: CGPoint) -> AndroidUIElement? {
        let containing = elements.filter { $0.bounds.contains(point) && $0.bounds.width > 0 && $0.bounds.height > 0 }
        let deepest = containing.max { $0.depth < $1.depth }
        guard let deepest else { return nil }
        if deepest.isInteresting { return deepest }
        return containing.filter(\.isInteresting).max { $0.depth < $1.depth } ?? deepest
    }

    public enum MatchError: Error, CustomStringConvertible, Equatable {
        case notFound(String)

        public var description: String {
            switch self {
            case let .notFound(query):
                return "No on-screen element has text or description matching \"\(query)\"."
            }
        }
    }

    /// Finds the element an agent means by `query`: exact label match beats prefix beats
    /// substring (case-insensitive); among equals, clickable and enabled win, then document
    /// order. Tapping a non-clickable label's center still lands on the clickable row or
    /// button that contains it, which is what receives the tap.
    public func match(text query: String) throws -> (element: AndroidUIElement, matchCount: Int) {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { throw MatchError.notFound(query) }
        func rank(_ element: AndroidUIElement) -> Int? {
            let candidates = [element.text, element.contentDescription, element.shortResourceID]
                .map { $0.lowercased() }
                .filter { !$0.isEmpty }
            if candidates.contains(needle) { return 0 }
            if candidates.contains(where: { $0.hasPrefix(needle) }) { return 1 }
            if candidates.contains(where: { $0.contains(needle) }) { return 2 }
            return nil
        }
        let ranked = elements.compactMap { element in rank(element).map { (element, $0) } }
            .filter { $0.0.bounds.width > 0 && $0.0.bounds.height > 0 }
        guard let best = ranked.map(\.1).min() else { throw MatchError.notFound(query) }
        let top = ranked.filter { $0.1 == best }.map(\.0)
        let chosen = top.first { $0.isClickable && $0.isEnabled } ?? top.first { $0.isEnabled } ?? top[0]
        return (chosen, top.count)
    }
}

private final class HierarchyParserDelegate: NSObject, XMLParserDelegate {
    var elements: [AndroidUIElement] = []
    private var depth = -1

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName: String?,
        attributes: [String: String] = [:]
    ) {
        guard elementName == "node" else { return }
        depth += 1
        elements.append(AndroidUIElement(
            index: elements.count,
            depth: depth,
            text: attributes["text"] ?? "",
            contentDescription: attributes["content-desc"] ?? "",
            resourceID: attributes["resource-id"] ?? "",
            className: attributes["class"] ?? "",
            packageName: attributes["package"] ?? "",
            isClickable: attributes["clickable"] == "true",
            isEnabled: attributes["enabled"] != "false",
            isFocused: attributes["focused"] == "true",
            isScrollable: attributes["scrollable"] == "true",
            bounds: Self.parseBounds(attributes["bounds"] ?? "")
        ))
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
        if elementName == "node" { depth -= 1 }
    }

    /// `[0,2616][256,2784]` → CGRect(0, 2616, 256, 168).
    static func parseBounds(_ text: String) -> CGRect {
        let numbers = text.split(whereSeparator: { !$0.isNumber && $0 != "-" }).compactMap { Double($0) }
        guard numbers.count == 4 else { return .zero }
        return CGRect(x: numbers[0], y: numbers[1], width: numbers[2] - numbers[0], height: numbers[3] - numbers[1])
    }
}
