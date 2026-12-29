public import CmuxNextCompat
public import Foundation

/// A design mode card as files, for a composer that takes files (the Chief's Home composer): the
/// card's text as `<name>.txt` and the crop as `<name>.png`, in a folder of the caller's.
public nonisolated struct BrowserDesignModeCardFiles: Sendable {
    /// Where the files go; made when missing.
    public let folder: URL

    public init(folder: URL) { self.folder = folder }

    /// Writes `card` (and `png` when there is one) and returns the files in that order.
    /// - Throws: A Cocoa file error when the folder or a file cannot be written.
    public func write(_ card: BrowserDesignModeCard, png: Data?) throws -> [URL] {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let stem = Self.fileStem(card.name)
        let text = folder.appendingPathComponent(stem + ".txt")
        try Data(card.text.utf8).write(to: text, options: .atomic)
        guard let png else { return [text] }
        let image = folder.appendingPathComponent(stem + ".png")
        try png.write(to: image, options: .atomic)
        return [text, image]
    }

    /// The card's name as one file name: no colon (Finder shows it as a slash), no slash.
    package static func fileStem(_ name: String) -> String {
        var copy = name
        let fast: String? = copy.withUTF8 { src in
            var hasSpecial = false
            for b in src {
                if b >= 0x80 { return nil }
                if b == 0x3A || b == 0x2F { hasSpecial = true }
            }
            // Trim leading/trailing ASCII whitespace and colons (colons are deleted before trim).
            var start = 0
            var end = src.count
            while start < end, isSkippedEdge(src[start]) { start += 1 }
            while end > start, isSkippedEdge(src[end - 1]) { end -= 1 }
            if start >= end { return "Design" }
            if !hasSpecial && start == 0 && end == src.count && src.count <= 120 { return name }
            let maxLen = min(end - start, 120)
            return String(unsafeUninitializedCapacity: maxLen) { dst in
                var di = 0
                var i = start
                while i < end && di < 120 {
                    let b = src[i]
                    i += 1
                    if b == 0x3A { continue }
                    dst[di] = (b == 0x2F) ? 0x2D : b
                    di += 1
                }
                return di
            }
        }
        if let fast { return fast }
        let cleaned = name.replacingOccurrences(of: ":", with: "").replacingOccurrences(of: "/", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return String((cleaned.isEmpty ? "Design" : cleaned).prefix(120))
    }

    @inline(__always)
    private static func isSkippedEdge(_ b: UInt8) -> Bool {
        b == 0x3A || b == 0x20 || (b >= 0x09 && b <= 0x0D)
    }
}
