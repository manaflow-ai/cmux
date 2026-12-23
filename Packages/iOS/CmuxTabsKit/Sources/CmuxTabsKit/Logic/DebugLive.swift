import Foundation

/// Diagnostic: weak references to objects by kind, to see which outlive a closed page.
public enum DebugLive {
    nonisolated(unsafe) private static var entries: [(kind: String, ref: () -> AnyObject?)] = []

    public static func note(_ kind: String, _ object: AnyObject) {
        entries.append((kind, { [weak object] in object }))
    }

    nonisolated(unsafe) public static var counts: [String: Int] = [:]
    public static func count(_ name: String) { counts[name, default: 0] += 1 }
    public static var countsText: String { counts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ",") }

    public static func alive() -> String {
        var counts: [String: Int] = [:]
        for entry in entries where entry.ref() != nil { counts[entry.kind, default: 0] += 1 }
        return counts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ",")
    }

    public static func living(_ kind: String) -> [AnyObject] {
        entries.filter { $0.kind == kind }.compactMap { $0.ref() }
    }
}
