// Drop-to-chip latency of the cmux NEXT chat composer for a screen recording dragged from a Finder window, measured
// from outside the app (scripts/measure/composer-drop-latency.sh compiles and runs it). Leo, 2026-11-28: "dragging
// and dropping attachments of any size should never take time to load ... It is a 30-second screen share video that
// I drag from the desktop in the Finder to the Composer."
//
//   swiftc -O -swift-version 5 -o droplat composer-drop-latency.swift
//   droplat make OUT.mov SECONDS WIDTH HEIGHT        a screen-recording-like H.264 movie (moving UI, text, a cursor)
//   droplat drop OUT_JSON SHOTS_DIR CMUX_PID FILE LABEL [SETTLE_S]
//
// drop: every read of another app and every input goes through the host's CuaDriver daemon (`cua-driver call`; it holds
// Accessibility and Screen Recording on the GUI capture minis, a fleet step's own process neither). It finds FILE's
// item in a Finder window in CuaDriver's accessibility tree (the driver reveals it with `open -R`), moves that Finder
// window over the top of the cmux window (set_window_frame, clear of the composer), polls CuaDriver stills of the cmux
// window alone (get_window_state; the display's still cut to the window where that gives no file) as fast as it
// answers, two calls at once (a sample's time is its call's middle; the interval and call length are in the result,
// CuaDriver gives no 60 Hz stream), and drags the item in one `drag` call: down on the item, 14 steps over 700 ms,
// up over the composer. t0 is when that call returns (the release was posted by then). Each frame is reduced to
// one hash per 8 px tile. With B0 the frame before the drag, B1 the last frame before t0 (it may wear a drop
// highlight) and F the frame SETTLE_S (default 10) after the drop, C is the tiles where F differs from B0 (minus
// tiles that changed by themselves during a quiet window before the drag):
//   chip_ms    the first frame after t0 where 25% of C differs from both B0 and B1 (something new is drawn where the
//              attachment ends up: the chip, in whatever look it first takes)
//   settle_ms  the first frame after t0 from which 95% of C equals F for good (the attachment's final look: its
//              poster, its length badge)
//   chip_from_release_ms  the first frame after the drag's release (its press plus duration) where 25% of C differs
//              from B0: drop-to-chip as a person sees it, as chip_ms misses a chip drawn before the drag call returns
// TARGET (after SETTLE_S): "chief" or "agent", the composer the drop lands on; the window middle otherwise.
// Prints DROPLAT <label> target <t> chip_from_release_ms <ms> chip_ms <ms> settle_ms <ms> tiles <|C|> frames <n> hz <samples a second>, or DROPLAT <label>
// blocked: <why>. Screenshots (PNG) of B0, B1, the chip frame, the settle frame and F go to SHOTS_DIR.

import AppKit
import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ImageIO

setvbuf(stdout, nil, _IOLBF, 0)
func say(_ s: String) { print("DROPLAT-LOG \(s)") }
func pump(_ seconds: Double) { RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds)) }
var timebase = mach_timebase_info_data_t()
mach_timebase_info(&timebase)
func ticksToMs(_ ticks: Int64) -> Double { Double(ticks) * Double(timebase.numer) / Double(timebase.denom) / 1e6 }

let args = CommandLine.arguments

// MARK: make

func makeMovie(_ path: String, seconds: Int, width: Int, height: Int) -> Bool {
    let url = URL(fileURLWithPath: path)
    try? FileManager.default.removeItem(at: url)
    guard let writer = try? AVAssetWriter(outputURL: url, fileType: .mov) else { return false }
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
        AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 12_000_000, AVVideoMaxKeyFrameIntervalKey: 60],
    ])
    input.expectsMediaDataInRealTime = false
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
    ])
    writer.add(input)
    guard writer.startWriting() else { say("writer: \(String(describing: writer.error))"); return false }
    writer.startSession(atSourceTime: .zero)
    let fps = 30, total = seconds * fps
    let font = NSFont.monospacedSystemFont(ofSize: CGFloat(height) / 60, weight: .regular)
    for index in 0..<total {
        while !input.isReadyForMoreMediaData { usleep(2000) }
        guard let pool = adaptor.pixelBufferPool else { return false }
        var made: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made)
        guard let buffer = made else { return false }
        CVPixelBufferLockBaseAddress(buffer, [])
        let space = CGColorSpaceCreateDeviceRGB()
        if let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height, bitsPerComponent: 8,
                                   bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: space,
                                   bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) {
            let t = Double(index) / Double(fps)
            context.setFillColor(CGColor(red: 0.12, green: 0.13, blue: 0.16, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            // Windows that move, a sidebar, scrolling text lines and a cursor: a screen share's look and its motion.
            context.setFillColor(CGColor(red: 0.2, green: 0.22, blue: 0.27, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: width / 6, height: height))
            for w in 0..<3 {
                let x = Double(width) * (0.2 + 0.25 * Double(w)) + 60 * sin(t + Double(w))
                let y = Double(height) * 0.2 + 40 * cos(t * 0.7 + Double(w))
                context.setFillColor(CGColor(red: 0.85 - 0.2 * Double(w), green: 0.86, blue: 0.9, alpha: 1))
                context.fill(CGRect(x: x, y: y, width: Double(width) * 0.22, height: Double(height) * 0.6))
            }
            let graphics = NSGraphicsContext(cgContext: context, flipped: false)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = graphics
            let lines = 40
            for line in 0..<lines {
                let n = (index / 3 + line) % 997
                let text = "line \(n): the quick brown fox \(String(repeating: "jumps ", count: 1 + n % 7)) t=\(String(format: "%.2f", t))"
                (text as NSString).draw(at: CGPoint(x: Double(width) * 0.22, y: Double(height) * (0.2 + 0.015 * Double(line))),
                                        withAttributes: [.font: font, .foregroundColor: NSColor.black])
            }
            NSGraphicsContext.restoreGraphicsState()
            context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            let cx = Double(width) * (0.5 + 0.4 * sin(t * 0.9)), cy = Double(height) * (0.5 + 0.4 * cos(t * 1.3))
            context.fill(CGRect(x: cx, y: cy, width: 24, height: 36))
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        if !adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(index), timescale: CMTimeScale(fps))) {
            say("append failed at \(index): \(String(describing: writer.error))"); return false
        }
    }
    input.markAsFinished()
    let done = DispatchSemaphore(value: 0)
    writer.finishWriting { done.signal() }
    done.wait()
    return writer.status == .completed
}

if args.count >= 2, args[1] == "make" {
    guard args.count >= 6, let s = Int(args[3]), let w = Int(args[4]), let h = Int(args[5]) else { exit(2) }
    let started = Date()
    let ok = makeMovie(args[2], seconds: s, width: w, height: h)
    let size = (try? FileManager.default.attributesOfItem(atPath: args[2])[.size] as? Int) ?? 0
    say("made \(args[2]) \(s)s \(w)x\(h) \(size) bytes in \(String(format: "%.1f", Date().timeIntervalSince(started)))s ok=\(ok)")
    exit(ok ? 0 : 1)
}

guard args.count >= 7, args[1] == "drop", let cmuxPid = pid_t(args[4]) else {
    FileHandle.standardError.write(Data("usage: droplat make OUT SECONDS W H | droplat drop OUT_JSON SHOTS CMUX_PID FILE LABEL [SETTLE_S [TARGET]]\n".utf8))
    exit(2)
}
let outFile = args[2], shotsDir = args[3], filePath = args[5], label = args[6]
let settle = args.count > 7 ? Double(args[7]) ?? 10 : 10
// TARGET: which composer the drop lands on. NIGHTLY shows two: the Chief page's (the middle column) and the agent
// chat's (the right pane, where palette.newAgentChat opens one). "chief" or "agent"; the old window middle otherwise.
let dropTarget = args.count > 8 ? args[8] : "middle"
var result: [String: Any] = ["label": label, "file": (filePath as NSString).lastPathComponent]
func finish(_ status: String) -> Never {
    result["status"] = status
    if status != "ok" { print("DROPLAT \(label) blocked: \(status)") }
    if let data = try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]) {
        try? data.write(to: URL(fileURLWithPath: outFile))
    }
    exit(status == "ok" ? 0 : 1)
}

// MARK: CuaDriver

// Every read of another app and every input goes through the host's CuaDriver daemon (`cua-driver call`): it holds
// Accessibility and Screen Recording on the GUI capture minis, and a fleet step's own process holds neither (step
// 5707769a on 2026-11-29: "no accessibility permission (Finder's item cannot be found)" for every drop).
let realHome: String = { if let pw = getpwuid(getuid()) { return String(cString: pw.pointee.pw_dir) }; return NSHomeDirectory() }()
let cuaPath: String = {
    let env = ProcessInfo.processInfo.environment["DROPLAT_CUA"] ?? ""
    for path in [env, "/Applications/CuaDriver.app/Contents/MacOS/cua-driver", "\(realHome)/.local/bin/cua-driver"]
    where !path.isEmpty && FileManager.default.isExecutableFile(atPath: path) { return path }
    return ""
}()

/// One CuaDriver tool call: its JSON answer (structuredContent's keys lifted to the top), or ["error": why].
func cua(_ tool: String, _ arguments: [String: Any], timeout: Double = 60) -> [String: Any] {
    guard !cuaPath.isEmpty else { return ["error": "no cua-driver"] }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: cuaPath)
    let json = (try? JSONSerialization.data(withJSONObject: arguments)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    process.arguments = ["call", tool, json]
    // The daemon's socket is under the login's own home; a fleet step runs with a HOME of its own.
    var env = ProcessInfo.processInfo.environment
    env["HOME"] = realHome
    env.removeValue(forKey: "CFFIXED_USER_HOME")
    process.environment = env
    let out = Pipe(), err = FileHandle(forWritingAtPath: "/dev/null")
    process.standardOutput = out
    process.standardError = err
    do { try process.run() } catch { return ["error": "cua-driver \(tool): \(error)"] }
    let deadline = DispatchWorkItem { if process.isRunning { process.terminate() } }
    DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: deadline)
    let data = out.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    deadline.cancel()
    guard var answer = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
        return ["error": "cua-driver \(tool): exit \(process.terminationStatus): \(String(decoding: data.suffix(300), as: UTF8.self))"]
    }
    if let structured = answer["structuredContent"] as? [String: Any] { for (k, v) in structured where answer[k] == nil { answer[k] = v } }
    if process.terminationStatus != 0 || (answer["isError"] as? Bool) == true, answer["error"] == nil {
        answer["error"] = "cua-driver \(tool): exit \(process.terminationStatus): \(String(decoding: data.prefix(300), as: UTF8.self))"
    }
    return answer
}
/// The first value under KEY anywhere in a reply.
func dig(_ object: Any?, _ key: String) -> Any? {
    if let d = object as? [String: Any] {
        if let v = d[key] { return v }
        for v in d.values { if let hit = dig(v, key) { return hit } }
    } else if let a = object as? [Any] {
        for v in a { if let hit = dig(v, key) { return hit } }
    }
    return nil
}
func num(_ v: Any?) -> Double? { (v as? NSNumber)?.doubleValue ?? (v as? String).flatMap { Double($0) } }
func rect(_ v: Any?) -> CGRect? {
    guard let d = v as? [String: Any], let x = num(d["x"]), let y = num(d["y"]),
          let w = num(d["w"] ?? d["width"]), let h = num(d["h"] ?? d["height"]) else { return nil }
    return CGRect(x: x, y: y, width: w, height: h)
}
/// Every element object (a frame and a role or label) in a get_window_state reply.
func elements(_ object: Any?, _ out: inout [[String: Any]]) {
    if let d = object as? [String: Any] {
        if d["frame"] != nil, d["role"] != nil || d["label"] != nil { out.append(d) }
        for v in d.values { elements(v, &out) }
    } else if let a = object as? [Any] {
        for v in a { elements(v, &out) }
    }
}
func short(_ object: Any) -> String {
    let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
    return String(decoding: data.prefix(300), as: UTF8.self)
}

// MARK: windows and frames

func cmuxWindow(_ pid: pid_t) -> (CGWindowID, CGRect)? {
    guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
    var best: (CGWindowID, CGRect)?, area: CGFloat = 0
    for w in list {
        guard (w[kCGWindowOwnerPID as String] as? Int).map({ pid_t($0) }) == pid, (w[kCGWindowLayer as String] as? Int) == 0,
              let b = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: b as CFDictionary),
              let id = w[kCGWindowNumber as String] as? Int else { continue }
        if r.width * r.height > area { area = r.width * r.height; best = (CGWindowID(id), r) }
    }
    return best
}

/// Screenshots through CuaDriver as fast as it answers: two callers at once, each taking the next file. A sample's
/// time is the middle of its call (the image was taken somewhere inside it); the calls' length is in the result.
final class Poller: @unchecked Sendable {
    let lock = NSLock()
    let dir: String, tool: String, base: [String: Any]
    var samples: [(t: UInt64, call: UInt64, path: String)] = []
    var errors: [String] = []
    var running = true, count = 0, live = 0
    init(dir: String, tool: String, base: [String: Any]) { self.dir = dir; self.tool = tool; self.base = base }
    func shot() -> Bool {
        lock.lock(); count += 1; let path = "\(dir)/f\(String(format: "%05d", count)).png"; lock.unlock()
        var args = base
        args["screenshot_out_file"] = path
        let a = mach_absolute_time()
        let reply = cua(tool, args, timeout: 30)
        let b = mach_absolute_time()
        lock.lock(); defer { lock.unlock() }
        guard reply["error"] == nil, FileManager.default.fileExists(atPath: path) else {
            if errors.count < 5 { errors.append((reply["error"] as? String) ?? "no file from \(tool)") }
            try? FileManager.default.removeItem(atPath: path)
            return false
        }
        samples.append((a + (b - a) / 2, b - a, path))
        return true
    }
    func start(_ callers: Int) {
        for _ in 0..<callers {
            lock.lock(); live += 1; lock.unlock()
            Thread.detachNewThread { [self] in
                while lock.withLock({ running }) { _ = shot() }
                lock.withLock { live -= 1 }
            }
        }
    }
    func stop() -> [(t: UInt64, call: UInt64, path: String)] {
        lock.withLock { running = false }
        while lock.withLock({ live }) > 0 { usleep(10_000) }
        return lock.withLock { samples.sorted { $0.t < $1.t } }
    }
}

func load(_ path: String, crop: CGRect?) -> CGImage? {
    guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
    guard let crop else { return image }
    let cut = crop.integral.intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
    return cut.isEmpty ? nil : image.cropping(to: cut)
}
/// One hash per 8 px tile of IMAGE.
func tiles(_ image: CGImage) -> [UInt64]? {
    let w = image.width, h = image.height, tile = 8
    guard let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
          let base = context.data else { return nil }
    context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
    let tx = (w + tile - 1) / tile, ty = (h + tile - 1) / tile
    var out = [UInt64](repeating: 1469598103934665603, count: tx * ty)
    for y in 0..<h {
        let row = base.advanced(by: y * w * 4).assumingMemoryBound(to: UInt32.self), trow = (y / tile) * tx
        for x in 0..<w {
            let i = trow + x / tile
            out[i] = (out[i] ^ UInt64(row[x])) &* 1099511628211
        }
    }
    return out
}

func save(_ image: CGImage?, _ name: String) {
    guard let image, let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: "\(shotsDir)/\(name).png") as CFURL, "public.png" as CFString, 1, nil) else { return }
    CGImageDestinationAddImage(dest, image, nil)
    CGImageDestinationFinalize(dest)
}

// MARK: drop

guard !cuaPath.isEmpty else { finish("host preflight: CuaDriver is missing (no /Applications/CuaDriver.app)") }
let granted = cua("check_permissions", [:])
let axGrant = dig(granted, "accessibility") as? Bool, srGrant = dig(granted, "screen_recording") as? Bool
result["permissions"] = ["cuadriver": cuaPath, "accessibility": axGrant.map { $0 as Any } ?? NSNull(),
                         "screen_recording": srGrant.map { $0 as Any } ?? NSNull()] as [String: Any]
say("permissions (CuaDriver) accessibility \(String(describing: axGrant)) screen_recording \(String(describing: srGrant))")
guard axGrant == true, srGrant == true else {
    finish("host preflight: CuaDriver has no Accessibility or Screen Recording grant (\(short(granted)))")
}
guard FileManager.default.fileExists(atPath: filePath) else { finish("no file at \(filePath)") }
guard let cmuxFound = cmuxWindow(cmuxPid) else { finish("no cmux window for pid \(cmuxPid)") }
let (cmuxID, cmuxRect) = cmuxFound
result["cmux_window"] = ["x": cmuxRect.minX, "y": cmuxRect.minY, "w": cmuxRect.width, "h": cmuxRect.height]
let scale = num(dig(cua("get_screen_size", [:]), "scale_factor")) ?? 2
func px(_ p: CGPoint) -> [String: Int] { ["x": Int((p.x * scale).rounded()), "y": Int((p.y * scale).rounded())] }

let name = (filePath as NSString).lastPathComponent
let stem = (name as NSString).deletingPathExtension
let folderName = ((filePath as NSString).deletingLastPathComponent as NSString).lastPathComponent
let stemHead = String(stem.prefix(12)), stemTail = String(stem.suffix(6))
/// What each Finder lookup saw, for the report when the item is not found.
var lookupTrail: [[String: Any]] = []
guard let finderApp = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first else { finish("Finder not running") }
let finderPid = finderApp.processIdentifier

/// FILE's item in a Finder window (the window named for its folder first): the window and the item's frame in
/// screen points, top-left origin, from CuaDriver's accessibility tree.
func findItem() -> (window: [String: Any], frame: CGRect)? {
    let listed = (dig(cua("list_windows", ["pid": finderPid]), "windows") as? [[String: Any]]) ?? []
    let windows = listed.filter { (rect($0["bounds"])?.width ?? 0) > 100 }
        .sorted { (($0["title"] as? String) == folderName ? 0 : 1) < (($1["title"] as? String) == folderName ? 0 : 1) }
    for window in windows {
        guard let id = window["window_id"] else { continue }
        // Finder's icons sit deep in its tree (scroll area, collection, cell, image): past the default depth. The
        // query projection can miss them, so the whole tree is walked once when it finds nothing.
        for query in [stem, nil] as [String?] {
            var args: [String: Any] = ["pid": finderPid, "window_id": id, "include_screenshot": false, "max_depth": 80, "max_elements": 8000]
            if let query { args["query"] = query }
            let state = cua("get_window_state", args, timeout: 90)
            var found: [[String: Any]] = []
            elements(state, &found)
            var best: (rank: Int, frame: CGRect)?
            for e in found {
                let text = ["label", "value", "title", "description", "identifier"].compactMap { e[$0] as? String }.joined(separator: "|")
                // Finder cuts a long name in its middle ("Screen Recording 2026-…AM.mov"): its two ends name it too.
                let named = text.contains(stem) || (text.contains(stemHead) && text.contains(stemTail))
                guard named, let f = rect(e["frame"]), f.width > 4, f.height > 4 else { continue }
                let rank = ((e["role"] as? String) ?? "").lowercased().contains("image") ? 0 : 1
                if best == nil || rank < best!.rank { best = (rank, f) }
            }
            if let best { return (window, best.frame) }
            lookupTrail.append(["window": window["title"] ?? NSNull(), "query": query ?? NSNull(), "elements": found.count,
                                "counts": ["element_count", "returned_element_count", "total_element_count", "elements_complete"]
                                    .reduce(into: [String: Any]()) { $0[$1] = dig(state, $1) ?? NSNull() },
                                "sample": found.prefix(40).map { e in ["role", "label", "value", "title"].compactMap { e[$0] as? String }.joined(separator: "|") },
                                "markdown_head": (dig(state, "tree_markdown") as? String).map { String($0.prefix(1500)) } ?? NSNull(),
                                "error": state["error"] ?? NSNull()])
        }
    }
    if windows.isEmpty { lookupTrail.append(["list_windows": short(listed)]) }
    return nil
}
// The Finder window over the top of the cmux window, clear of the composer at its bottom.
let finderTarget = CGRect(x: cmuxRect.minX + 40, y: cmuxRect.minY + 60, width: min(560, cmuxRect.width - 80), height: min(320, cmuxRect.height * 0.4))

/// The folder's Finder window (by title; `open -R` opened it), from CuaDriver's window list.
func finderWindow() -> [String: Any]? {
    let listed = (dig(cua("list_windows", ["pid": finderPid]), "windows") as? [[String: Any]]) ?? []
    let wide = listed.filter { (rect($0["bounds"])?.width ?? 0) > 100 }
    if wide.isEmpty { lookupTrail.append(["list_windows": short(listed)]) }
    return wide.first { ($0["title"] as? String) == folderName } ?? wide.first
}
/// One still of WINDOW through CuaDriver (no accessibility tree), into the shots folder.
func finderShot(_ id: Any, _ tag: String) -> CGImage? {
    let path = "\(shotsDir)/\(label)-finder-\(tag).png"
    try? FileManager.default.removeItem(atPath: path)
    let reply = cua("get_window_state", ["pid": finderPid, "window_id": id, "include_accessibility_tree": false, "screenshot_out_file": path], timeout: 30)
    if let error = reply["error"] { lookupTrail.append(["shot": tag, "error": error]) }
    return load(path, crop: nil)
}
/// The biggest cluster of 8 px tiles that differ between A and B (gaps of up to two tiles joined), in image px.
/// The item's icon and name are the biggest change when it comes into the folder; the status bar's count is small.
func changedCluster(_ a: CGImage, _ b: CGImage) -> CGRect? {
    guard a.width == b.width, a.height == b.height, let ta = tiles(a), let tb = tiles(b) else { return nil }
    let tx = (a.width + 7) / 8, ty = (a.height + 7) / 8
    var on = Set((0..<ta.count).filter { ta[$0] != tb[$0] }), best: [Int] = []
    while let seed = on.first {
        on.remove(seed)
        var group = [seed], queue = [seed]
        while let i = queue.popLast() {
            let x = i % tx, y = i / tx
            for dy in -3...3 { for dx in -3...3 {
                let nx = x + dx, ny = y + dy
                guard nx >= 0, ny >= 0, nx < tx, ny < ty, on.remove(ny * tx + nx) != nil else { continue }
                group.append(ny * tx + nx); queue.append(ny * tx + nx)
            } }
        }
        if group.count > best.count { best = group }
    }
    guard best.count >= 4 else { return nil }
    let xs = best.map { $0 % tx }, ys = best.map { $0 / tx }
    return CGRect(x: xs.min()! * 8, y: ys.min()! * 8, width: (xs.max()! - xs.min()! + 1) * 8, height: (ys.max()! - ys.min()! + 1) * 8)
}
/// The item's frame in screen points: CuaDriver answers Finder's accessibility tree as markdown with no frames
/// (step afea601d, 2026-11-29: 409 elements, none with a frame), so the item is found by sight. The
/// file is hidden (a dot name in its folder), the window pictured, the file shown again and pictured again: the
/// pixels that changed are its icon and name.
func findItemBySight(_ window: [String: Any]) -> CGRect? {
    guard let id = window["window_id"], let bounds = rect(window["bounds"]) else { return nil }
    let hidden = ((filePath as NSString).deletingLastPathComponent as NSString).appendingPathComponent(".droplat-\(name)")
    do { try FileManager.default.moveItem(atPath: filePath, toPath: hidden) } catch {
        lookupTrail.append(["hide": "\(error)"]); return nil
    }
    pump(2.0) // Finder hears of the change through FSEvents, about a second
    let without = finderShot(id, "without")
    do { try FileManager.default.moveItem(atPath: hidden, toPath: filePath) } catch {
        lookupTrail.append(["show": "\(error)"]); finish("could not put \(name) back: \(error)")
    }
    // Finder draws the item within a few seconds; the first still that differs, then one more to let it settle.
    var with: CGImage?, cluster: CGRect?
    let until = Date().addingTimeInterval(8)
    while Date() < until {
        pump(0.5)
        guard let without, let shot = finderShot(id, "with") else { continue }
        if let c = changedCluster(without, shot) { pump(0.7); with = finderShot(id, "with") ?? shot; cluster = with.flatMap { changedCluster(without, $0) } ?? c; break }
    }
    guard let without, let with, let cluster else {
        lookupTrail.append(["sight": without == nil ? "no still without the item" : "no change once the item came back"]); return nil
    }
    let k = Double(without.width) / bounds.width
    let frame = CGRect(x: bounds.minX + cluster.minX / k, y: bounds.minY + cluster.minY / k, width: cluster.width / k, height: cluster.height / k)
    lookupTrail.append(["sight": ["px": [cluster.minX, cluster.minY, cluster.width, cluster.height], "image": [with.width, with.height],
                                  "bounds": [bounds.minX, bounds.minY, bounds.width, bounds.height], "points": [frame.minX, frame.minY, frame.width, frame.height]]])
    return frame
}

var finderWin: [String: Any]?
let windowUntil = Date().addingTimeInterval(30)
while finderWin == nil, Date() < windowUntil { finderWin = finderWindow(); if finderWin == nil { pump(0.5) } }
guard let firstWin = finderWin, let finderID = firstWin["window_id"] else {
    result["finder_lookup"] = Array(lookupTrail.suffix(6)); finish("no Finder window for \(folderName)")
}
let moved = cua("set_window_frame", ["pid": finderPid, "window_id": finderID, "x": finderTarget.minX, "y": finderTarget.minY,
                                     "width": finderTarget.width, "height": finderTarget.height])
if let error = moved["error"] { say("set_window_frame: \(error)") }
_ = cua("bring_to_front", ["pid": finderPid, "window_id": finderID])
pump(1.0)
let movedWin = (dig(cua("list_windows", ["pid": finderPid]), "windows") as? [[String: Any]])?
    .first { "\($0["window_id"] ?? "")" == "\(finderID)" } ?? firstWin
// The accessibility tree first (where it carries frames), then by sight.
var itemRect: CGRect? = findItem()?.frame
result["finder_locate"] = itemRect == nil ? "sight" : "accessibility"
if itemRect == nil { itemRect = findItemBySight(movedWin) }
result["finder_lookup"] = Array(lookupTrail.suffix(6))
guard let itemRect else { finish("no Finder item named \(name) (finder_lookup has what the tree and the stills saw)") }
// The icon's middle: the cluster is the icon over its name (an accessibility frame is the icon alone).
let start = CGPoint(x: itemRect.midX, y: result["finder_locate"] as? String == "sight" ? itemRect.minY + itemRect.height * 0.35 : itemRect.midY)
// Fractions of the window read off NIGHTLY 1.0.0-nightly.4624602551001 at 1100x720: sidebar to 0.21, Chief to 0.60,
// the agent pane after; both composers sit about 80 pt above the bottom. The chip/settle shots show where it went.
let targetX: CGFloat = dropTarget == "chief" ? 0.405 : dropTarget == "agent" ? 0.80 : 0.5
let target = CGPoint(x: cmuxRect.minX + cmuxRect.width * targetX, y: cmuxRect.maxY - (dropTarget == "middle" ? 70 : 84))
result["target"] = dropTarget
result["drag"] = ["from": [start.x, start.y], "to": [target.x, target.y], "scale": scale,
                  "finder": [finderTarget.minX, finderTarget.minY, finderTarget.width, finderTarget.height]] as [String: Any]
if finderTarget.contains(target) { finish("the Finder window would cover the composer (cmux window too short: \(cmuxRect))") }

// Frames: CuaDriver's still of the cmux window alone (as the ScreenCaptureKit window filter was: neither the
// Finder window nor the drag image is in it), or, where that answers no file, the display's still cut to the window.
var frameDirBuf = [CChar](repeating: 0, count: Int(PATH_MAX))
let frameDir = (realpath(shotsDir, &frameDirBuf) != nil ? String(cString: frameDirBuf) : shotsDir) + "/frames-\(label)"
try? FileManager.default.createDirectory(atPath: frameDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o777])
var poller = Poller(dir: frameDir, tool: "get_window_state",
                    base: ["pid": cmuxPid, "window_id": Int(cmuxID), "include_accessibility_tree": false])
var crop: CGRect? = nil
if !poller.shot() {
    say("window still failed (\(poller.errors.first ?? "?")); display stills cut to the window")
    poller = Poller(dir: frameDir, tool: "get_desktop_state", base: [:])
    guard poller.shot(), let first = poller.samples.first, let image = load(first.path, crop: nil) else {
        finish("CuaDriver gave no screenshot: \(poller.errors.first ?? "?")")
    }
    let k = Double(image.width) / (num(dig(cua("get_screen_size", [:]), "width")) ?? Double(image.width) / scale)
    crop = CGRect(x: cmuxRect.minX * k, y: cmuxRect.minY * k, width: cmuxRect.width * k, height: cmuxRect.height * k)
}
result["capture"] = ["tool": poller.tool, "crop": crop.map { [$0.minX, $0.minY, $0.width, $0.height] as Any } ?? NSNull()] as [String: Any]

_ = cua("move_cursor", ["scope": "desktop", "delivery_mode": "foreground", "x": px(start)["x"]!, "y": px(start)["y"]!])
poller.start(2)
pump(1.2) // quiet window: tiles that change by themselves (a caret, a spinner) are noise
let tQuiet = mach_absolute_time()
pump(2.4)  // over two caret blinks: a blinking caret is noise, not the chip
let tDown = mach_absolute_time()
let wallDown = Date().timeIntervalSince1970
// One call presses on the item, drags in 14 steps over 700 ms and releases over the composer.
let dragDuration = 700
// A desktop drag from Finder (a background app to CuaDriver) is refused as background_unavailable unless it may
// move the pointer: the step owns the console session, so foreground delivery is what a person dragging does.
var dragArgs: [String: Any] = ["scope": "desktop", "delivery_mode": "foreground", "steps": 14, "duration_ms": dragDuration]
dragArgs["from_x"] = px(start)["x"]; dragArgs["from_y"] = px(start)["y"]
dragArgs["to_x"] = px(target)["x"]; dragArgs["to_y"] = px(target)["y"]
let dragged = cua("drag", dragArgs, timeout: 30)
// t0: the drag call returned, so the release was posted (no later than this; the call's length is in the result).
let t0 = mach_absolute_time()
let wallUp = Date().timeIntervalSince1970
result["mouse_up_unix"] = wallUp
result["drag_call_ms"] = ticksToMs(Int64(t0) - Int64(tDown))
result["drag_reply"] = short(dragged)
if let error = dragged["error"] { _ = poller.stop(); finish("drag: \(error)") }
pump(settle)
let samples = poller.stop()
let paths = samples.map(\.path)

var frames: [(t: UInt64, tiles: [UInt64], path: String)] = []
var size: (Int, Int)?
for s in samples {
    guard let image = load(s.path, crop: crop) else { continue }
    if size == nil { size = (image.width, image.height) }
    guard size! == (image.width, image.height), let hashed = tiles(image) else { continue }
    frames.append((s.t, hashed, s.path))
}
func removeFrames() {
    for path in paths { try? FileManager.default.removeItem(atPath: path) }
    try? FileManager.default.removeItem(atPath: frameDir)  // empty now: only this run's stills were in it
}
let calls = samples.map { ticksToMs(Int64($0.call)) }.sorted()
let gaps = zip(frames.dropFirst(), frames).map { ticksToMs(Int64($0.t) - Int64($1.t)) }.sorted()
let median = { (v: [Double]) -> Double in v.isEmpty ? 0 : v[v.count / 2] }
result["sample_interval_ms"] = ["median": median(gaps), "max": gaps.last ?? 0, "min": gaps.first ?? 0]
result["sample_call_ms"] = ["median": median(calls), "max": calls.last ?? 0]
result["poll_errors"] = poller.errors
say("\(label) frames by \(poller.tool): \(frames.count), interval median \(String(format: "%.0f", median(gaps))) ms max \(String(format: "%.0f", gaps.last ?? 0)) ms, call median \(String(format: "%.0f", median(calls))) ms")
guard frames.count > 10, let fin = frames.last?.tiles else { removeFrames(); finish("too few frames (\(frames.count)): \(poller.errors.first ?? "")") }
let i0 = max(0, (frames.lastIndex { $0.t < tDown } ?? 0)), i1 = max(0, (frames.lastIndex { $0.t < t0 } ?? 0))
let quietFrom = frames.firstIndex { $0.t >= tQuiet } ?? 0
let b0 = frames[i0].tiles, b1 = frames[i1].tiles
var noise = Set<Int>()
for i in stride(from: max(1, quietFrom), to: i0, by: 1) { for (k, v) in frames[i].tiles.enumerated() where v != frames[i - 1].tiles[k] { noise.insert(k) } }
let changed = (0..<fin.count).filter { fin[$0] != b0[$0] && !noise.contains($0) }
result["tiles_changed"] = changed.count
result["noise_tiles"] = noise.count
result["frames"] = frames.count
func image(_ i: Int?) -> CGImage? { i.flatMap { load(frames[$0].path, crop: crop) } }
if changed.isEmpty {
    save(image(i0), "\(label)-b0"); save(image(frames.count - 1), "\(label)-final"); removeFrames()
    finish("nothing changed in the cmux window: the drop did not take")
}
var chip: Int?, settled: Int?
for i in (i1 + 1)..<frames.count {
    let tiles = frames[i].tiles
    let fresh = changed.reduce(0) { $0 + ((tiles[$1] != b0[$1] && tiles[$1] != b1[$1]) ? 1 : 0) }
    if chip == nil, fresh * 4 >= changed.count { chip = i }
    let matching = changed.reduce(0) { $0 + (tiles[$1] == fin[$1] ? 1 : 0) }
    if matching * 100 >= changed.count * 95 { if settled == nil { settled = i } } else { settled = nil }
}
let ms = { (i: Int?) -> Double? in i.map { ticksToMs(Int64(frames[$0].t) - Int64(t0)) } }
let chipMs = ms(chip), settleMs = ms(settled)
// The release comes inside the drag call (the call returns some 300 ms after it), so the chip can be drawn before t0
// and so sit in B1. chip_from_release_ms: the first frame after tDown + the drag's duration where 25% of C differs
// from B0 (an upper bound on drop-to-chip; negative if the chip shows during the drag's last steps).
let tRelease = tDown + UInt64(Double(dragDuration) * 1_000_000 * Double(timebase.denom) / Double(timebase.numer))
let chipFromRelease: Double? = ((i0 + 1)..<frames.count).first { i in
    changed.reduce(0) { $0 + (frames[i].tiles[$1] != b0[$1] ? 1 : 0) } * 4 >= changed.count
}.map { ticksToMs(Int64(frames[$0].t) - Int64(tRelease)) }
result["chip_from_release_ms"] = chipFromRelease.map { $0 as Any } ?? NSNull()
result["drag_duration_ms"] = dragDuration
var hz = 0.0
if frames.count > 2 { hz = Double(frames.count - 1) / (ticksToMs(Int64(frames.last!.t) - Int64(frames.first!.t)) / 1000) }
result["chip_ms"] = chipMs.map { $0 as Any } ?? NSNull()
result["settle_ms"] = settleMs.map { $0 as Any } ?? NSNull()
result["capture_hz"] = hz
// Every frame's change count after the drop: the attachment's looks over time, for reading.
result["timeline"] = ((i1)..<frames.count).compactMap { i -> [String: Any]? in
    guard i == i1 || frames[i].tiles != frames[i - 1].tiles else { return nil }
    let tiles = frames[i].tiles
    return ["ms": ticksToMs(Int64(frames[i].t) - Int64(t0)),
            "fresh": changed.reduce(0) { $0 + ((tiles[$1] != b0[$1] && tiles[$1] != b1[$1]) ? 1 : 0) },
            "final": changed.reduce(0) { $0 + (tiles[$1] == fin[$1] ? 1 : 0) }]
}
save(image(i0), "\(label)-b0"); save(image(i1), "\(label)-b1"); save(image(chip), "\(label)-chip")
save(image(settled), "\(label)-settle"); save(image(frames.count - 1), "\(label)-final")
removeFrames()
let fmt = { (v: Double?) in v.map { String(format: "%.1f", $0) } ?? "none" }
print("DROPLAT \(label) target \(dropTarget) chip_from_release_ms \(fmt(chipFromRelease)) chip_ms \(fmt(chipMs)) settle_ms \(fmt(settleMs)) tiles \(changed.count) frames \(frames.count) hz \(String(format: "%.0f", hz))")
finish("ok")
