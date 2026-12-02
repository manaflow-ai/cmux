import Foundation

extension CEFShimLibrary {
    /// Each function by symbol name: `dlsym` on the opened shim, or a test's stand-ins (`resolving`).
    nonisolated struct Resolver {
        let symbol: (String) -> UnsafeMutableRawPointer?

        func callAsFunction<T>(_ name: String) throws(LoadError) -> T {
            guard let symbol = symbol(name) else { throw .missingSymbol(name) }
            return unsafeBitCast(symbol, to: T.self)
        }

        /// A function only newer shims export: nil when this one has none.
        func optional<T>(_ name: String) -> T? {
            symbol(name).map { unsafeBitCast($0, to: T.self) }
        }
    }
}
