// cmux-iphone-cable: the iPhone Cable helper (plans/cmux-next/iphone-wired-stream.md). It loads Xcode's CoreDevice
// frameworks, then the shim (libIPhoneCoreDeviceShim.dylib, beside this executable), checks the shim's ABI, and runs a
// JSON-lines loop for the app: one request per stdin line, one answer per stdout line, in order. It decides nothing:
// the app's Rust rules (cmux-phone-core cable.rs) read `hello` into readiness and plan every input as the timed events
// `run` sends. It keeps one CoreDevice session per phone, so a phone's first-send cost is paid once.
//
// Fails soft: whatever does not load (no Xcode, a CoreDevice without a symbol the shim needs, a shim of another ABI) is
// reported by `hello` and every other request answers `{"ok":false,"error":"not_loaded"}`; nothing crashes.
//
//   cmux-iphone-cable [serve]   the loop (stdin closed: exit)
//   cmux-iphone-cable hello     one hello line, then exit
//
// Requests (`id` is echoed):
//   {"id":1,"op":"hello"}  -> {"id":1,"ok":true,"protocol":1,"loaded":true,"core_device":"699.4","shim_abi":2,
//                              "expected_shim_abi":3}  (loaded false: "stage" core_device|frameworks|shim|abi, "error")
//   {"id":2,"op":"devices"} -> {"id":2,"ok":true,"devices":[{"udid":..,"name":..,"identifier":..}]}
//   {"id":3,"op":"open","udid":U} -> {"id":3,"ok":true,"reused":false,"ms":..}
//   {"id":4,"op":"run","udid":U,"steps":[{"touch":{"x":0.5,"y":1,"phase":"down","edge":"bottom"},"after_ms":16},
//            {"key":{"usage":11,"down":true},"after_ms":8},{"button":{"page":12,"usage":64,"down":true},"after_ms":80}]}
//        -> {"id":4,"ok":true,"sent":3,"ms":..,"first_ms":..,"plan_ms":..,"events_ms":..}  (failed: "step" index, "error")
//        Steps are paced to the plan (CmuxNextPhone's CablePacing.swift): step i is due at the sum of the earlier
//        steps' after_ms. A touch move sends no barrier unless the plan holds after it or ends the run;
//        "barriers":"every" sends one after every event.
//   {"id":5,"op":"screenshot","udid":U,"path":P,"display":D?} -> {"id":5,"ok":true,"ms":..,"capture_ms":..,"width":..,
//        "height":..}  (a PNG at P, through the open session; the app falls back to devicectl when this fails)
//   {"id":6,"op":"close","udid":U}

import Darwin
import Foundation

/// The protocol this helper speaks (cmux-phone-core cable.rs `HELPER_PROTOCOL`).
let helperProtocol = 1
/// The shim ABI this helper calls (the shim's `iu_cd_abi_version`).
let expectedShimABI: Int32 = 4

let coreDevicePath = "/Library/Developer/PrivateFrameworks/CoreDevice.framework"
let frameworks = [
    "\(coreDevicePath)/Versions/A/CoreDevice",
    "/Library/Developer/PrivateFrameworks/CoreDeviceUtilities.framework/Versions/A/CoreDeviceUtilities",
]

typealias StringFn = @convention(c) () -> UnsafeMutablePointer<CChar>?
typealias OpenFn = @convention(c) (UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar>?
typealias TouchFn = @convention(c) (Int32, Double, Double, Int32, Int32, Int32) -> UnsafeMutablePointer<CChar>?
typealias ButtonFn = @convention(c) (Int32, Int32, Int32, Int32) -> UnsafeMutablePointer<CChar>?
typealias KeyFn = @convention(c) (Int32, Int32, Int32) -> UnsafeMutablePointer<CChar>?
typealias ScreenshotFn = @convention(c) (Int32, UnsafePointer<CChar>?, UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar>?
typealias ABIFn = @convention(c) () -> Int32
typealias FreeFn = @convention(c) (UnsafeMutablePointer<CChar>?) -> Void
typealias CloseFn = @convention(c) (Int32) -> Void

struct Shim {
    let list: StringFn
    let open: OpenFn
    let touch: TouchFn
    let button: ButtonFn
    let key: KeyFn
    let screenshot: ScreenshotFn
    let free: FreeFn
    let close: CloseFn

    /// Calls a shim function that answers JSON, and frees the answer.
    func answer(_ pointer: UnsafeMutablePointer<CChar>?) -> [String: Any] {
        guard let pointer else { return ["ok": false, "error": "the shim answered nothing"] }
        defer { free(pointer) }
        let data = Data(bytes: pointer, count: strlen(pointer))
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? ["ok": false, "error": "unreadable shim answer"]
    }
}

/// What loading found: the shim, or where it stopped and why.
struct Loaded {
    var shim: Shim?
    var hello: [String: Any]
}

func coreDeviceVersion() -> String? {
    let info = NSDictionary(contentsOfFile: "\(coreDevicePath)/Resources/Info.plist")
    return info?["CFBundleVersion"] as? String
}

func shimPath() -> String {
    if let path = ProcessInfo.processInfo.environment["CMUX_IPHONE_CABLE_SHIM"], !path.isEmpty { return path }
    let executable = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
    return executable.deletingLastPathComponent().appendingPathComponent("libIPhoneCoreDeviceShim.dylib").path
}

func load() -> Loaded {
    var hello: [String: Any] = ["ok": true, "protocol": helperProtocol, "expected_shim_abi": Int(expectedShimABI), "loaded": false]
    func stop(_ stage: String, _ error: String) -> Loaded {
        hello["stage"] = stage
        hello["error"] = error
        return Loaded(shim: nil, hello: hello)
    }
    guard let version = coreDeviceVersion() else { return stop("core_device", "Xcode's CoreDevice is not installed") }
    hello["core_device"] = version
    for path in frameworks where dlopen(path, RTLD_NOW | RTLD_GLOBAL) == nil {
        return stop("frameworks", String(cString: dlerror()))
    }
    // A CoreDevice that lacks a symbol the shim needs fails here, naming the symbol.
    guard let handle = dlopen(shimPath(), RTLD_NOW | RTLD_LOCAL) else { return stop("shim", String(cString: dlerror())) }
    func symbol<T>(_ name: String, _ type: T.Type) -> T? {
        dlsym(handle, name).map { unsafeBitCast($0, to: type) }
    }
    guard let abi = symbol("iu_cd_abi_version", ABIFn.self) else { return stop("abi", "the shim has no iu_cd_abi_version") }
    let shimABI = abi()
    hello["shim_abi"] = Int(shimABI)
    guard shimABI == expectedShimABI else { return stop("abi", "shim ABI \(shimABI), helper wants \(expectedShimABI)") }
    guard let list = symbol("iu_cd_list", StringFn.self), let open = symbol("iu_cd_open", OpenFn.self),
          let touch = symbol("iu_cd_touch", TouchFn.self), let button = symbol("iu_cd_button", ButtonFn.self),
          let key = symbol("iu_cd_key", KeyFn.self), let screenshot = symbol("iu_cd_screenshot", ScreenshotFn.self),
          let free = symbol("iu_cd_free", FreeFn.self),
          let close = symbol("iu_cd_close", CloseFn.self)
    else { return stop("abi", "the shim lacks a function of ABI \(expectedShimABI)") }
    hello["loaded"] = true
    return Loaded(shim: Shim(list: list, open: open, touch: touch, button: button, key: key, screenshot: screenshot,
                                     free: free, close: close), hello: hello)
}

func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000 }

/// The loop's state: the shim and the open session per phone. Only the loop's thread touches it.
final class Helper {
    let loaded: Loaded
    var sessions: [String: Int32] = [:]

    init(_ loaded: Loaded) { self.loaded = loaded }

    func handle(_ request: [String: Any]) -> [String: Any] {
        let op = request["op"] as? String ?? ""
        if op == "hello" { return loaded.hello }
        guard let shim = loaded.shim else {
            return ["ok": false, "error": "not_loaded", "stage": loaded.hello["stage"] ?? NSNull()]
        }
        switch op {
        case "devices":
            var answer = shim.answer(shim.list())
            answer["devices"] = answer["devices"] ?? [Any]()
            return answer
        case "open":
            guard let udid = request["udid"] as? String else { return ["ok": false, "error": "bad_request"] }
            return open(shim, udid)
        case "run":
            guard let udid = request["udid"] as? String, let steps = request["steps"] as? [[String: Any]] else {
                return ["ok": false, "error": "bad_request"]
            }
            return run(shim, udid, steps, everyBarrier: request["barriers"] as? String == "every")
        case "screenshot":
            guard let udid = request["udid"] as? String, let path = request["path"] as? String else {
                return ["ok": false, "error": "bad_request"]
            }
            return screenshot(shim, udid, path, request["display"] as? String)
        case "close":
            if let udid = request["udid"] as? String, let session = sessions.removeValue(forKey: udid) { shim.close(session) }
            return ["ok": true]
        default:
            return ["ok": false, "error": "unknown_op"]
        }
    }

    func open(_ shim: Shim, _ udid: String) -> [String: Any] {
        if sessions[udid] != nil { return ["ok": true, "reused": true, "ms": 0] }
        var answer = udid.withCString { shim.answer(shim.open($0)) }
        if answer["ok"] as? Bool == true, let session = answer["session"] as? Int {
            sessions[udid] = Int32(session)
            answer["reused"] = false
        }
        return answer
    }

    func run(_ shim: Shim, _ udid: String, _ steps: [[String: Any]], everyBarrier: Bool) -> [String: Any] {
        let first = send(shim, udid, steps, everyBarrier: everyBarrier)
        // A session that went stale (the phone slept, its tunnel dropped) fails its first event: open again once.
        guard first["ok"] as? Bool != true, first["step"] as? Int == 0, first["reused"] as? Bool == true else { return first }
        return send(shim, udid, steps, everyBarrier: everyBarrier)
    }

    func screenshot(_ shim: Shim, _ udid: String, _ path: String, _ display: String?) -> [String: Any] {
        var answer: [String: Any] = [:]
        // A stale session fails the capture: open again once, as `run` does.
        for attempt in 0..<2 {
            let reused = sessions[udid] != nil
            let opened = open(shim, udid)
            guard opened["ok"] as? Bool == true, let session = sessions[udid] else { return opened }
            answer = path.withCString { pathC in
                if let display { return display.withCString { shim.answer(shim.screenshot(session, $0, pathC)) } }
                return shim.answer(shim.screenshot(session, nil, pathC))
            }
            answer["reused"] = reused
            guard answer["ok"] as? Bool != true, reused, attempt == 0 else { return answer }
            sessions.removeValue(forKey: udid)
            shim.close(session)
        }
        return answer
    }

    func send(_ shim: Shim, _ udid: String, _ steps: [[String: Any]], everyBarrier: Bool) -> [String: Any] {
        let reused = sessions[udid] != nil
        let opened = open(shim, udid)
        guard opened["ok"] as? Bool == true, let session = sessions[udid] else { return opened }
        let start = now()
        var firstMs: Double?
        var eventsMs = 0.0
        var pacing = CablePacing()
        var lastTouch: (x: Double, y: Double, edge: Int32)?
        for (index, step) in steps.enumerated() {
            // A gesture's own timing, from the plan, capped as before.
            let wait = Double(min(max(step["after_ms"] as? Int ?? 0, 0), 30_000))
            let eventStart = now()
            let answer = event(shim, session, step, &lastTouch) { phase in
                everyBarrier || CablePacing.barrier(phase: phase, isLast: index == steps.count - 1, waitMs: wait)
            }
            eventsMs += now() - eventStart
            firstMs = firstMs ?? answer["ms"] as? Double
            guard answer["ok"] as? Bool == true else {
                // Never leave a finger down on the phone.
                if let touch = lastTouch { shim.free(shim.touch(session, touch.x, touch.y, 2, touch.edge, 1)) }
                sessions.removeValue(forKey: udid)
                shim.close(session)
                return ["ok": false, "step": index, "reused": reused, "error": answer["error"] ?? "failed"]
            }
            let sleep = pacing.sleepMs(after: wait, elapsedMs: now() - start)
            if sleep > 0 { usleep(useconds_t(sleep * 1000)) }
        }
        return ["ok": true, "sent": steps.count, "ms": now() - start, "first_ms": firstMs ?? 0, "reused": reused,
                "plan_ms": pacing.dueMs, "events_ms": eventsMs]
    }

    func event(_ shim: Shim, _ session: Int32, _ step: [String: Any],
               _ lastTouch: inout (x: Double, y: Double, edge: Int32)?, barrier: (Int32) -> Bool) -> [String: Any] {
        if let touch = step["touch"] as? [String: Any] {
            let (x, y) = (touch["x"] as? Double ?? -1, touch["y"] as? Double ?? -1)
            guard (0...1).contains(x), (0...1).contains(y) else { return ["ok": false, "error": "touch outside the unit square"] }
            let phases = ["down": Int32(0), "move": 1, "up": 2]
            let edges = ["none": Int32(0), "top": 1, "bottom": 2, "left": 3, "right": 4]
            guard let phase = phases[touch["phase"] as? String ?? ""] else { return ["ok": false, "error": "bad touch phase"] }
            let edge = edges[touch["edge"] as? String ?? "none"] ?? 0
            let answer = shim.answer(shim.touch(session, x, y, phase, edge, barrier(phase) ? 1 : 0))
            lastTouch = phase == 2 ? nil : (x, y, edge)
            return answer
        }
        if let key = step["key"] as? [String: Any], let usage = key["usage"] as? Int {
            return shim.answer(shim.key(session, Int32(usage), key["down"] as? Bool == true ? 1 : 0))
        }
        if let button = step["button"] as? [String: Any], let page = button["page"] as? Int, let usage = button["usage"] as? Int {
            return shim.answer(shim.button(session, Int32(page), Int32(usage), button["down"] as? Bool == true ? 1 : 0))
        }
        return ["ok": false, "error": "unknown step"]
    }
}

func write(_ object: [String: Any]) {
    let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data(#"{"ok":false}"#.utf8)
    FileHandle.standardOutput.write(data + Data("\n".utf8))
}

func serve(_ helper: Helper) {
    while let line = readLine(strippingNewline: true) {
        guard !line.isEmpty else { continue }
        guard let request = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else {
            write(["ok": false, "error": "bad_request"])
            continue
        }
        var answer = helper.handle(request)
        answer["id"] = request["id"] ?? NSNull()
        write(answer)
    }
    exit(0)
}

signal(SIGPIPE, SIG_IGN)
let command = CommandLine.arguments.dropFirst().first ?? "serve"
// CoreDevice delivers some callbacks on the main queue: the loop runs on its own thread, the main run loop turns.
let worker = Thread {
    let loaded = load()
    if command == "hello" {
        write(loaded.hello)
        exit(loaded.shim == nil ? 2 : 0)
    }
    serve(Helper(loaded))
}
worker.stackSize = 4 << 20
worker.start()
RunLoop.main.run()
