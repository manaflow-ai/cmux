import Foundation

/// Finds CmuxScreenEngine, the libwebrtc half of screen sharing (ScreenEngineABI.swift).
///
/// Where the engine is linked in (the iPhone app, cmux Remote, cmux-vnc-host, tests), its entry
/// class is already registered with the Objective-C runtime. The macOS app does not link it:
/// libwebrtc is 12.3 MB with 24,925 rebases and 6 initializers that dyld would run before main()
/// (CMUX-631, hq#40694), so the first screen stream (or the screen stream child, at start) dlopens `CmuxScreenEngine.framework` from the
/// app's Frameworks folder instead.
public enum ScreenEngine {
    /// The entry class's Objective-C name; bump with an ABI change.
    static let entryClassName = "CmuxScreenEngineEntryV1"
    /// Found once, on first use (a lazy `static let` runs exactly once, thread-safe), then kept.
    private static let found: Result<any ScreenEngineEntry, VNCWebRTCError> = locate()

    /// Loads the engine if it is not loaded yet; true when it is available. Cheap after the first call.
    @discardableResult
    public static func load() -> Bool { (try? require()) != nil }

    /// The engine, loading it on first use.
    static func require() throws -> any ScreenEngineEntry { try found.get() }

    /// A linked-in engine's class is in the Objective-C runtime already (ObjC class lists are
    /// never dead-stripped); otherwise dlopen the image and look again.
    private static func locate() -> Result<any ScreenEngineEntry, VNCWebRTCError> {
        if let entry = instantiate() { return .success(entry) }
        var tried: [String] = []
        for path in candidatePaths() {
            tried.append(path)
            if dlopen(path, RTLD_NOW | RTLD_LOCAL) != nil, let entry = instantiate() { return .success(entry) }
        }
        let last = dlerror().map { String(cString: $0) } ?? "none"
        return .failure(.peer("the screen engine (CmuxScreenEngine) is not in this app: tried \(tried.joined(separator: ", ")); last dlopen error: \(last)"))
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
