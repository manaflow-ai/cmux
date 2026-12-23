import Foundation

// simdrive: the app's simulator stack (SimulatorKit HID + CoreSimulator accessibility bridge, copied from
// CmuxNextPhone) behind one JSON line per request on stdin, one JSON line per reply on stdout.
// Requests: {"cmd":"size"} {"cmd":"tap","x":,"y":} {"cmd":"swipe","from_x":,"from_y":,"to_x":,"to_y":,"seconds":}
// {"cmd":"type","text":} {"cmd":"key","key":,"modifiers":[],"repeat":} {"cmd":"button","button":} {"cmd":"tree"}
setvbuf(stdout, nil, _IOLBF, 0)
let udid = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : ""
let developerDir = ProcessInfo.processInfo.environment["DEVELOPER_DIR"] ?? "/Applications/Xcode.app/Contents/Developer"

func reply(_ object: [String: Any]) {
    let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{\"ok\":false}".utf8)
    FileHandle.standardOutput.write(data + Data("\n".utf8))
}

func elementJSON(_ e: PhoneElement) -> [String: Any] {
    ["type": e.role, "label": e.label, "identifier": e.identifier, "value": e.value,
     "frame": [e.frame.x, e.frame.y, e.frame.width, e.frame.height], "children": e.children.map(elementJSON)]
}

let keyTable: [Character: (UInt32, Bool)] = {
    var t: [Character: (UInt32, Bool)] = [:]
    for (i, c) in "abcdefghijklmnopqrstuvwxyz".enumerated() { t[c] = (UInt32(4 + i), false) }
    for (i, c) in "ABCDEFGHIJKLMNOPQRSTUVWXYZ".enumerated() { t[c] = (UInt32(4 + i), true) }
    for (i, c) in "1234567890".enumerated() { t[c] = (UInt32(0x1E + i), false) }
    for (i, c) in "!@#$%^&*()".enumerated() { t[c] = (UInt32(0x1E + i), true) }
    let rest: [(Character, UInt32, Bool)] = [(" ", 0x2C, false), ("\n", 0x28, false), ("-", 0x2D, false), ("_", 0x2D, true),
        ("=", 0x2E, false), ("+", 0x2E, true), (".", 0x37, false), (">", 0x37, true), (",", 0x36, false), ("<", 0x36, true),
        ("/", 0x38, false), ("?", 0x38, true), (";", 0x33, false), (":", 0x33, true), ("'", 0x34, false), ("\"", 0x34, true)]
    for (c, u, s) in rest { t[c] = (u, s) }
    return t
}()

let buttons: [String: UInt32] = ["home": 0x40, "lock": 0x30, "volume-up": 0xE9, "volume-down": 0xEA, "siri": 0xCF]

@MainActor
func handle(_ hid: SimulatorKitHID, _ req: [String: Any]) async throws -> [String: Any] {
    let cmd = req["cmd"] as? String ?? ""
    func num(_ k: String, _ d: Double = 0) -> Double { (req[k] as? NSNumber)?.doubleValue ?? d }
    switch cmd {
    case "size":
        let s = try await hid.screenSize(of: udid)
        return ["ok": true, "width": s.width, "height": s.height]
    case "tap", "swipe":
        let s = try await hid.screenSize(of: udid)
        var touches: [PhoneTouch] = []
        if cmd == "tap" {
            let x = num("x") / s.width, y = num("y") / s.height
            touches = [PhoneTouch(phase: .began, x: x, y: y, offset: .zero), PhoneTouch(phase: .ended, x: x, y: y, offset: .milliseconds(50))]
        } else {
            let fx = num("from_x") / s.width, fy = num("from_y") / s.height, tx = num("to_x") / s.width, ty = num("to_y") / s.height
            let seconds = max(0.05, num("seconds", 0.3)), frames = max(2, Int(seconds / 0.016))
            touches.append(PhoneTouch(phase: .began, x: fx, y: fy, offset: .zero))
            for i in 1...frames {
                let f = Double(i) / Double(frames)
                touches.append(PhoneTouch(phase: .moved, x: fx + (tx - fx) * f, y: fy + (ty - fy) * f, offset: .milliseconds(Int64(16 * i))))
            }
            touches.append(PhoneTouch(phase: .ended, x: tx, y: ty, offset: .milliseconds(Int64(16 * frames + 16))))
        }
        try await hid.send(touches: touches, to: udid)
        return ["ok": true]
    case "type":
        let text = req["text"] as? String ?? ""
        var strokes: [PhoneKeyStroke] = []
        for c in text {
            guard let (u, shift) = keyTable[c] else { return ["ok": false, "error": "no US key for \(c)"] }
            strokes.append(PhoneKeyStroke(usage: u, shift: shift))
        }
        try await hid.send(keys: strokes, to: udid)
        return ["ok": true]
    case "key":
        let name = req["key"] as? String ?? ""
        let mods = PhoneKeyModifiers(names: req["modifiers"] as? [String] ?? []) ?? []
        let count = max(1, Int(num("repeat", 1)))
        let usage: UInt32
        var shift = mods.contains(.shift)
        if let key = PhoneKey(rawValue: name) { usage = key.usage }
        else if name.count == 1, let (u, s) = keyTable[name.first!] { usage = u; shift = shift || s }
        else { return ["ok": false, "error": "unknown key \(name)"] }
        let stroke = PhoneKeyStroke(usage: usage, shift: shift, command: mods.contains(.command), control: mods.contains(.control), option: mods.contains(.option))
        try await hid.send(keys: Array(repeating: stroke, count: count), to: udid)
        return ["ok": true]
    case "button":
        let name = req["button"] as? String ?? ""
        guard let usage = buttons[name] else { return ["ok": false, "error": "unsupported button \(name)", "code": "unsupported"] }
        try await hid.press(page: 0x0C, usage: usage, on: udid)
        return ["ok": true]
    case "tree":
        let root = try await hid.accessibilityTree(of: udid)
        return ["ok": true, "root": elementJSON(root)]
    case "stop":
        exit(0)
    default:
        return ["ok": false, "error": "unknown cmd \(cmd)"]
    }
}

Task { @MainActor in
    let hid = SimulatorKitHID(developerDirectory: developerDir)
    reply(["ok": hid.isAvailable(), "hello": "simdrive", "udid": udid])
    while let line = readLine() {
        guard let data = line.data(using: .utf8), let req = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            reply(["ok": false, "error": "bad json"]); continue
        }
        do { reply(try await handle(hid, req)) } catch { reply(["ok": false, "error": "\(error)"]) }
    }
    exit(0)
}
RunLoop.main.run()
