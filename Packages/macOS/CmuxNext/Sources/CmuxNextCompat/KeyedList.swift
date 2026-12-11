/// An ordered list whose elements are also found by a string key in O(1). `first { $0.id == key }` over a list that
/// grows with a person's use (machines, sessions) costs O(n) a lookup, so a pass that looks up every element is
/// O(n^2). The list keeps its order and every `Collection` read; `subscript(key:)` and `contains(key:)` answer from an
/// index kept with each insert and removal. Keys are unique: a second element with a held key is not added.
///
/// Leo's NIGHTLY 45a777e (176 machines, 2026-11-29) spent 193 ms of each second of main-thread time in Settings'
/// runner-link watch, 744 of its 1,030 samples walking `MachineRegistry.cloud` for one id at a time.
public struct KeyedList<Element>: RandomAccessCollection {
    public typealias Index = Int

    private var elements: [Element] = []
    private var keys: [String] = []
    private var positions: [String: Int] = [:]

    public init() {}

    public var startIndex: Int { elements.startIndex }
    public var endIndex: Int { elements.endIndex }
    public subscript(position: Int) -> Element { elements[position] }

    /// The element with `key`, nil when none has it.
    public subscript(key key: String) -> Element? { positions[key].map { elements[$0] } }

    public func contains(key: String) -> Bool { positions[key] != nil }

    /// Appends `element` under `key`; when the list already holds `key` nothing is added (returns false).
    @discardableResult
    public mutating func append(_ element: Element, key: String) -> Bool {
        guard positions[key] == nil else { return false }
        positions[key] = elements.count
        elements.append(element)
        keys.append(key)
        return true
    }

    /// Removes and returns the element with `key` (O(n) for the elements after it), nil when none has it.
    public mutating func remove(key: String) -> Element? {
        guard let index = positions.removeValue(forKey: key) else { return nil }
        keys.remove(at: index)
        let removed = elements.remove(at: index)
        for later in index..<keys.count { positions[keys[later]] = later }
        return removed
    }
}
