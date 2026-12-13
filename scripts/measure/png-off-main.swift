#!/usr/bin/env swift
// Hang-watch 3cbda935f7 before/after: how long a PNG encode blocks the main thread.
// Before: NSBitmapImageRep(cgImage:).representation(using: .png) on the main thread (what the favicon path did).
// After:  the CGImage taken on main, encoded on a detached task (CGImage.pngDataOffMain in CmuxNextCompat/OffMainPNG.swift);
//         main is blocked only for the hand-off. The main thread's blocked time is measured by a 1 ms main-queue ticker:
//         the longest gap between ticks.
// Run on a Mac:  swift scripts/measure/png-off-main.swift [width height runs [pressure]]
// Fleet: scripts/bench/cmux-bench png-off-main --host fleet (scripts/measure/png-off-main.sh runs it idle and under
// `memory_pressure -l warn`, the field case: 20 GB swap). Each sample prints a `PNG-OFF-MAIN arm=... ms=...` line.
import AppKit
import ImageIO

let args = CommandLine.arguments.dropFirst().compactMap(Int.init)
let pressure = CommandLine.arguments.dropFirst().first { Int($0) == nil } ?? "idle"
let width = args.count > 0 ? args[0] : 2800, height = args.count > 1 ? args[1] : 1800, runs = args.count > 2 ? args[2] : 10

func makeImage() -> CGImage {
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.displayP3)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    for i in 0..<64 { // stripes plus noise: a page-like image, not a flat fill
        context.setFillColor(red: CGFloat(i % 7) / 7, green: CGFloat(i % 5) / 5, blue: CGFloat(i % 3) / 3, alpha: 1)
        context.fill(CGRect(x: 0, y: i * height / 64, width: width, height: height / 64))
    }
    let pixels = context.data!.bindMemory(to: UInt32.self, capacity: context.bytesPerRow / 4 * height)
    var seed: UInt32 = 1
    for i in stride(from: 0, to: context.bytesPerRow / 4 * height, by: 3) { seed = seed &* 1_664_525 &+ 1_013_904_223; pixels[i] ^= seed & 0x0F0F0F }
    return context.makeImage()!
}

func encodeOffMain(_ image: CGImage) -> Data? {
    let data = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else { return nil }
    CGImageDestinationAddImage(destination, image, nil)
    return CGImageDestinationFinalize(destination) ? data as Data : nil
}

/// Longest main-thread gap while `body` runs (ms), measured by a 1 ms main-queue timer.
@MainActor func blocked(_ body: @MainActor () async -> Void) async -> Double {
    var last = DispatchTime.now().uptimeNanoseconds, worst: UInt64 = 0
    let timer = Timer(timeInterval: 0.001, repeats: true) { _ in
        let now = DispatchTime.now().uptimeNanoseconds
        worst = max(worst, now - last); last = now
    }
    RunLoop.main.add(timer, forMode: .common)
    try? await Task.sleep(for: .milliseconds(20))
    last = DispatchTime.now().uptimeNanoseconds; worst = 0
    await body()
    try? await Task.sleep(for: .milliseconds(20))
    timer.invalidate()
    return Double(worst) / 1e6
}

func median(_ values: [Double]) -> Double { values.sorted()[values.count / 2] }

Task { @MainActor in
    let image = makeImage()
    var before: [Double] = [], after: [Double] = [], bytes = 0
    for _ in 0..<runs {
        before.append(await blocked {
            bytes = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.count ?? 0
        })
        after.append(await blocked {
            _ = await Task.detached(priority: .utility) { encodeOffMain(image) }.value
        })
    }
    for (arm, values) in [("before", before), ("after", after)] {
        for ms in values { print(String(format: "PNG-OFF-MAIN arm=%@ pressure=%@ ms=%.2f", arm, pressure, ms)) }
    }
    print("png \(width)x\(height), \(bytes / 1024) KiB, \(runs) runs, main thread blocked (longest gap, ms):")
    print(String(format: "  before (main-thread NSBitmapImageRep encode): median %.1f  max %.1f", median(before), before.max()!))
    print(String(format: "  after  (detached CGImageDestination encode):  median %.1f  max %.1f", median(after), after.max()!))
    exit(0)
}
RunLoop.main.run()
