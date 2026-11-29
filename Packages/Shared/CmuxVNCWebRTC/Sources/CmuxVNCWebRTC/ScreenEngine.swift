import Foundation

/// Finds CmuxScreenEngine, the libwebrtc half of screen sharing (ScreenEngineABI.swift).
///
/// Where the engine is linked in (the iPhone app, cmux Remote, cmux-vnc-host, tests), its entry
/// class is already registered with the Objective-C runtime. The macOS app does not link it:
/// libwebrtc is 12.3 MB with 24,925 rebases and 6 initializers that dyld would run before main()
/// (CMUX-631, hq#40694), so the first screen stream dlopens `CmuxScreenEngine.framework` from the
/// app's Frameworks folder instead.
public enum ScreenEngine {
    /// The entry class's Objective-C name; bump with an ABI change.
    static let entryClassName = "CmuxScreenEngineEntryV1"
    private static let lock = NSLock()
    // crash-allow: read and written only under `lock`.
    nonisolated(unsafe) private static var entry: (any ScreenEngineEntry)?
    // crash-allow: read and written only under `lock`.
    nonisolated(unsafe) private static var failure: String?

    /// Registers a linked-in engine (`ScreenEngine.register(ScreenEngineEntryV1())`). Optional:
    /// a linked-in engine is also found by name.
    public static func register(_ engine: any ScreenEngineEntry) {
        lock.withLock { entry = engine }
    }

    /// Loads the engine if it is not loaded yet; true when it is available. Cheap after the first call.
    @discardableResult
    public static func load() -> Bool { (try? require()) != nil }

    /// The engine, loading it on first use.
    static func require() throws -> any ScreenEngineEntry {
        try lock.withLock {
            if let entry { return entry }
            if let failure { throw VNCWebRTCError.peer(failure) }
            if let found = instantiate() {
                entry = found
                return found
            }
            var tried: [String] = []
            for path in candidatePaths() {
                tried.append(path)
                if dlopen(path, RTLD_NOW | RTLD_LOCAL) != nil, let found = instantiate() {
                    entry = found
                    return found
                }
            }
            let message = "the screen engine (CmuxScreenEngine) is not in this app: tried \(tried.joined(separator: ", ")); last dlopen error: \(dlerror().map { String(cString: $0) } ?? "none")"
            failure = message
            throw VNCWebRTCError.peer(message)
        }
    }

    private static func instantiate() -> (any ScreenEngineEntry)? {
        guard let type = NSClassFromString(entryClassName) as? NSObject.Type else { return nil }
        return type.init() as? any ScreenEngineEntry
    }

    /// Where the engine can be: `CMUX_SCREEN_ENGINE_PATH`, the app's Frameworks folder, the
    /// loader's rpaths, and next to the executable (a SwiftPM build's libCmuxScreenEngine.dylib).
    static func candidatePaths() -> [String] {
        var paths: [String] = []
        if let override = ProcessInfo.processInfo.environment["CMUX_SCREEN_ENGINE_PATH"], !override.isEmpty { paths.append(override) }
        if let frameworks = Bundle.main.privateFrameworksURL {
            paths.append(frameworks.appendingPathComponent("CmuxScreenEngine.framework/CmuxScreenEngine").path)
            paths.append(frameworks.appendingPathComponent("libCmuxScreenEngine.dylib").path)
        }
        paths.append("@rpath/CmuxScreenEngine.framework/CmuxScreenEngine")
        paths.append("@rpath/libCmuxScreenEngine.dylib")
        if let executable = Bundle.main.executableURL?.deletingLastPathComponent() {
            paths.append(executable.appendingPathComponent("libCmuxScreenEngine.dylib").path)
            paths.append(executable.appendingPathComponent("PackageFrameworks/CmuxScreenEngine.framework/CmuxScreenEngine").path)
        }
        return paths
    }
}
