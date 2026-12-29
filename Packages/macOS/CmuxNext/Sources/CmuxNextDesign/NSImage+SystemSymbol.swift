public import AppKit
import CmuxNextCompat

extension NSImage {
    /// Drawn for a symbol name this Mac's public SF Symbols catalog lacks (``systemSymbol(_:fallback:accessibilityDescription:)``).
    public nonisolated static let fallbackSymbolName = "questionmark.square.dashed"

    private nonisolated static let symbolAvailabilityCache = Mutex<[String: Bool]>([:])
    private nonisolated static let maxSymbolAvailabilityEntries = 512

    /// Whether `name` is in this Mac's public SF Symbols catalog: `NSImage(systemSymbolName:)` resolves it.
    /// - Parameter name: An SF Symbol name (`hammer.fill`).
    public nonisolated static func isSystemSymbol(_ name: String) -> Bool {
        guard !name.isEmpty else { return false }
        if let cached = symbolAvailabilityCache.withLock({ $0[name] }) { return cached }
        let exists = NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil
        symbolAvailabilityCache.withLock { cache in
            if cache.count >= maxSymbolAvailabilityEntries { cache.removeAll(keepingCapacity: true) }
            cache[name] = exists
        }
        return exists
    }

    /// The public SF Symbol `name`, else `fallback`'s symbol, else nil.
    ///
    /// Use it for every symbol name that comes from data (a workspace or profile icon, a harness profile, a status from
    /// the CLI, a catalog): such a name can be misspelled, a newer system's, or private. A symbol only ever comes from the
    /// public catalog (`NSImage(systemSymbolName:)`), never from a system bundle such as `CoreGlyphsPrivate.bundle`: on
    /// macOS 27.3 a configured variant (`withSymbolConfiguration`) of a symbol the public catalog lacks aborts the app
    /// ("NSImage requested a variant from a symbol that wasn't found in the asset catalog").
    /// - Parameters:
    ///   - name: An SF Symbol name.
    ///   - fallback: The symbol drawn when `name` is not one; nil to answer nil instead.
    ///   - accessibilityDescription: The image's VoiceOver description.
    public nonisolated static func systemSymbol(_ name: String, fallback: String? = fallbackSymbolName,
                                                accessibilityDescription: String? = nil) -> NSImage? {
        if !name.isEmpty, symbolAvailabilityCache.withLock({ $0[name] }) != false {
            if let image = NSImage(systemSymbolName: name, accessibilityDescription: accessibilityDescription) {
                symbolAvailabilityCache.withLock { cache in
                    if cache[name] == nil {
                        if cache.count >= maxSymbolAvailabilityEntries { cache.removeAll(keepingCapacity: true) }
                        cache[name] = true
                    }
                }
                return image
            }
            symbolAvailabilityCache.withLock { cache in
                if cache.count >= maxSymbolAvailabilityEntries { cache.removeAll(keepingCapacity: true) }
                cache[name] = false
            }
        }
        guard let fallback, fallback != name, !fallback.isEmpty else { return nil }
        return NSImage(systemSymbolName: fallback, accessibilityDescription: accessibilityDescription)
    }
}
