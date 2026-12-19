/// Why the CEF runtime could not load or start (``CEFRuntime/loadLibrary(_:signatureChecker:)``).
enum CEFBootError: Error, CustomStringConvertible {
    case notEmbedded
    case untrusted(String)
    case shim(CEFShimLibrary.LoadError)
    case framework(String)
    /// NSApp is not a CefAppProtocol NSApplication subclass.
    case application
    case initialize

    var description: String {
        switch self {
        case .notEmbedded: "runtime not embedded"
        case .untrusted(let item): "runtime signature: \(item)"
        case .shim(let error): "shim: \(error)"
        case .framework(let message): message
        case .application: "NSApp does not conform to CefAppProtocol"
        case .initialize: "CefInitialize failed"
        }
    }
}
