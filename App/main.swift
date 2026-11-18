// Xcode target `cmux-next`: all app code lives in Packages/macOS/CmuxNext.
//
// Contents/MacOS/cmux is this stub; the code is Contents/Frameworks/CmuxNextApp.framework
// (Packages/macOS/CmuxNext/Package.swift, CMUX-629). Chromium's code-sign clone hard-links
// the main executable on every launch, and XProtect then scans that file again before the
// next launch: a stub costs milliseconds, the 100 MB executable cost about 500 ms.
// The framework exports only `cmux_next_*` C symbols (CmuxNextApp.swift); a live code
// build links CmuxNextApp statically and still exports them.
//
// THROWAWAY experiment A (lane/fresh-install-expA, not for merge): the stub links no
// CmuxNextApp at load time (no symbol reference, -dead_strip_dylibs), so dyld runs this main
// before the framework is mapped. Marks, in LaunchMarkSink's format: `stub_main` first,
// `stub_framework_loaded` after the dlopen, `stub_window` when the stub's window is ordered
// front. The window needs NSApp, and NSApp's class (CmuxApplication) lives in the framework:
// NSApplication.shared fixes the class on first use, so the window comes after the dlopen.
import AppKit


/// The FIFO CMUX_NEXT_LAUNCH_MARKS_PATH (only when no CMUX_NEXT_LAUNCH_MARKS_FD, as the app does).
/// Kept open, so the reader never sees EOF before the app opens its own.
let stubMarksFD: Int32 = {
    guard getenv("CMUX_NEXT_LAUNCH_MARKS_FD") == nil, let path = getenv("CMUX_NEXT_LAUNCH_MARKS_PATH") else { return -1 }
    return open(path, O_WRONLY | O_NONBLOCK | O_CLOEXEC)
}()

/// `<name> <ms since process start>\n`, process start from sysctl KERN_PROC_PID as LaunchTimesRecorder reads it.
@MainActor func stubMark(_ name: String) {
    var now = timeval()
    gettimeofday(&now, nil)
    guard stubMarksFD >= 0 else { return }
    var info = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.stride
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
    guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return }
    let start = info.kp_proc.p_un.__p_starttime
    let tenths = ((Int(now.tv_sec) - Int(start.tv_sec)) * 1_000_000 + Int(now.tv_usec) - Int(start.tv_usec)) / 100
    let line = "\(name) \(tenths / 10).\(tenths % 10)\n"
    _ = line.withCString { write(stubMarksFD, $0, strlen($0)) }
}

stubMark("stub_main")

#if CMUX_LIVE_CODE
// A live code build links CmuxNextApp statically: keep the reference so the link keeps it.
@_silgen_name("cmux_next_app_main")
func cmuxNextAppMain()
#endif

func stubLookup(_ name: String, in handle: UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer? {
    dlsym(handle ?? UnsafeMutableRawPointer(bitPattern: -2), name) // -2: RTLD_DEFAULT
}

var stubFramework: UnsafeMutableRawPointer?
if stubLookup("cmux_next_app_main", in: nil) == nil {
    // dyld expands @executable_path in dlopen to this executable's directory (Contents/MacOS).
    let framework = "@executable_path/../Frameworks/CmuxNextApp.framework/CmuxNextApp"
    guard let handle = dlopen(framework, RTLD_NOW) else {
        fputs("cmux: dlopen \(framework): \(dlerror().map { String(cString: $0) } ?? "unknown")\n", stderr); exit(1)
    }
    stubFramework = handle
}
stubMark("stub_framework_loaded")
guard let stubEntry = stubLookup("cmux_next_app_main", in: stubFramework) else {
    fputs("cmux: dlsym cmux_next_app_main: \(dlerror().map { String(cString: $0) } ?? "unknown")\n", stderr); exit(1)
}

// The app's delegating malloc zone goes in while the process has one thread (CmuxNextApp.main's
// first step), before AppKit's window starts any; the app's own call then finds it in place.
if let zone = stubLookup("cmux_next_early_malloc_zone", in: stubFramework) {
    unsafeBitCast(zone, to: (@convention(c) () -> Void).self)()
}

// The app's NSApplication subclass, so NSApplication.shared is the app's own instance.
if let appClass = NSClassFromString("CmuxNextApp.CmuxApplication") as? NSApplication.Type {
    _ = appClass.shared
    showStage0Window() // App/Stage0Window.swift
    stubMark("stub_window")
} else {
    fputs("cmux: CmuxNextApp.CmuxApplication not found: no stub window\n", stderr)
}

#if CMUX_LIVE_CODE
cmuxNextAppMain()
#else
unsafeBitCast(stubEntry, to: (@convention(c) () -> Void).self)()
#endif
