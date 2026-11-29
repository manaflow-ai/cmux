// attach-main-thread (scripts/measure/attach-main-thread.sh compiles it): main-thread ms of the work an image
// attachment's Copy and drag start do, the way the code did before cmux#68683 (eager TIFF, full-picture drag image)
// and after (a TIFF data provider, the type's icon with the picture decoded off main). Dev measurement only.
// Usage: attach-main-thread [--runs N] [--sizes 4032x3024,8064x6048]. Prints one JSON line per size and case.
import AppKit
import ImageIO
import UniformTypeIdentifiers

func arg(_ name: String) -> String? {
    let a = CommandLine.arguments
    guard let i = a.firstIndex(of: name), i + 1 < a.count else { return nil }
    return a[i + 1]
}
let runs = max(3, Int(arg("--runs") ?? "15") ?? 15)
let sizes: [(Int, Int)] = (arg("--sizes") ?? "4032x3024,8064x6048").split(separator: ",").compactMap {
    let p = $0.split(separator: "x").compactMap { Int($0) }
    return p.count == 2 ? (p[0], p[1]) : nil
}

/// A photo-like PNG (noise over gradients, so it does not compress to nothing) of w x h pixels.
func makePNG(_ w: Int, _ h: Int) -> Data {
    let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    let buf = ctx.data!.assumingMemoryBound(to: UInt8.self)
    var seed: UInt32 = 0x9E37_79B9
    for y in 0..<h {
        let row = buf + y * ctx.bytesPerRow
        for x in 0..<w {
            seed = seed &* 1_664_525 &+ 1_013_904_223
            let n = UInt8(truncatingIfNeeded: seed >> 26)
            row[x * 4] = UInt8(truncatingIfNeeded: x * 255 / w) &+ n
            row[x * 4 + 1] = UInt8(truncatingIfNeeded: y * 255 / h) &+ n
            row[x * 4 + 2] = 128 &+ n
        }
    }
    let out = NSMutableData()
    let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
    CGImageDestinationFinalize(dest)
    return out as Data
}

final class LazyTIFF: NSObject, NSPasteboardItemDataProvider {
    let source: Data
    init(source: Data) { self.source = source }
    func pasteboard(_ p: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        if let tiff = NSImage(data: source)?.tiffRepresentation { item.setData(tiff, forType: .tiff) }
    }
}

/// What AppKit does with a drag image at begin: render it at its drag size.
func render(_ image: NSImage) {
    var rect = CGRect(origin: .zero, size: image.size)
    _ = image.cgImage(forProposedRect: &rect, context: nil, hints: nil)
}

let cases: [(String, (Data, URL) -> Void)] = [
    ("copy-before", { data, _ in  // HomeAttachmentPasteboard / AgentPaneImageCopies before: TIFF made at Copy
        let item = NSPasteboardItem()
        item.setData(data, forType: .png)
        if let tiff = NSImage(data: data)?.tiffRepresentation { item.setData(tiff, forType: .tiff) }
    }),
    ("copy-after", { data, _ in  // after: the TIFF waits for a reader that asks for it
        let item = NSPasteboardItem()
        item.setData(data, forType: .png)
        item.setDataProvider(LazyTIFF(source: data), forTypes: [.tiff])
    }),
    ("drag-start-before", { _, file in  // HomeAttachmentDrag.preview before: the whole picture, read and drawn
        guard let image = NSImage(contentsOf: file), image.size.width > 0 else { return }
        let scale = 240 / max(image.size.width, image.size.height)
        image.size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        render(image)
    }),
    ("drag-start-after", { _, file in  // after: the type's icon; the picture is decoded off main later
        let type = UTType(filenameExtension: file.pathExtension) ?? .data
        let icon = NSWorkspace.shared.icon(for: type)
        icon.size = CGSize(width: 64, height: 64)
        render(icon)
    }),
]

let dir = FileManager.default.temporaryDirectory.appendingPathComponent("attach-main-thread-\(getpid())")
try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: dir) }
for (w, h) in sizes {
    let data = makePNG(w, h)
    let file = dir.appendingPathComponent("photo-\(w)x\(h).png")
    try? data.write(to: file)
    for (name, body) in cases {
        body(data, file)  // warm caches and code once
        var ms: [Double] = []
        for _ in 0..<runs {
            let t0 = DispatchTime.now().uptimeNanoseconds
            autoreleasepool { body(data, file) }
            ms.append(Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6)
        }
        ms.sort()
        let med = ms[ms.count / 2], p90 = ms[min(ms.count - 1, ms.count * 9 / 10)]
        print(String(format: "{\"case\":\"%@\",\"pixels\":\"%dx%d\",\"png_mb\":%.1f,\"runs\":%d,\"main_ms_median\":%.2f,\"main_ms_p90\":%.2f}",
                     name, w, h, Double(data.count) / 1e6, runs, med, p90))
        fflush(stdout)
    }
}
