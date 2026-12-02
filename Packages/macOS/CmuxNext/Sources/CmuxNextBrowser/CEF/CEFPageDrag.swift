import Foundation

/// A page's file drags as the shim reports them.
nonisolated enum CEFPageDrag {
    /// The file URLs of a PAGE_DRAG_ENTER event's JSON array of absolute paths.
    static func paths(_ json: String) -> [URL] {
        guard let paths = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String] else { return [] }
        return paths.filter { $0.hasPrefix("/") }.map { URL(fileURLWithPath: $0) }
    }
}
