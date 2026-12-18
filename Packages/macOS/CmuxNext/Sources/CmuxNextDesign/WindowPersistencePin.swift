public import Foundation

/// Turns off AppKit's window restoration ("Resume") for this process, before `NSApplication` starts.
///
/// cmux restores its own windows from the daemon (`WindowRecordSaver`, the launch snapshot) and gives
/// AppKit no restoration class, so nothing AppKit saves is ever read back. Saving it was not free:
/// after a key, first-responder, frame or activation change, AppKit's persistent-UI flush ran
/// `-[NSWindow encodeRestorableStateWithCoder:]` on the main thread for every titled window, and each
/// encode asks the WindowServer for the window's Space name (`SLSWindowServerClientSpaceCopyName`), a
/// synchronous round trip. On a busy Mac (load 36, WindowServer at 47% CPU) that flush took 1.5 s of
/// a 30 s `sample` of the main thread (6.4%, more than every Core Animation commit together): typed
/// keys waited behind it. Chromium's page windows already skip it (CEFShim
/// `StopChromiumWindowRestorationData`); this covers cmux's own windows (the main window, Settings,
/// DevTools, onboarding).
///
/// `ApplePersistence` is the key AppKit's persistent-UI manager reads to decide whether it saves at
/// all (`defaults write -g ApplePersistence -bool no` is the system-wide switch). The pin goes in the
/// argument domain, which outranks the global one, like ``ScrollerStylePin``.
///
/// ```swift
/// WindowPersistencePin().apply(to: .standard) // in main(), before NSApplication
/// ```
public struct WindowPersistencePin {
    /// AppKit's switch for saving window state.
    public static let key = "ApplePersistence"

    public init() {}

    /// Puts `false` under ``key`` in `defaults`' argument domain, keeping its other launch arguments.
    public func apply(to defaults: UserDefaults) {
        var arguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        arguments[Self.key] = false
        // setVolatileDomain refuses a name that is already set: replace the domain whole.
        defaults.removeVolatileDomain(forName: UserDefaults.argumentDomain)
        defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
    }
}
