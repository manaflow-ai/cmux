// Reads `debug.window_record` frames (JPEG, the window as composited) and prints, per frame, where the split divider
// and the left pane's trailing top right button are, in image pixels (scripts/cmux-next/top-right-divider-lag.py).
//
//   top-right-divider-lag-frames DIR WINDOW_W_PT BAND_TOP_PT BAND_BOTTOM_PT PROBE_Y_PT
//
// The right pane is a terminal painted magenta (its Ghostty config), so the divider is the first magenta column on
// the probe row. The button is the rightmost ink in the tab row band (BAND_TOP_PT..BAND_BOTTOM_PT, from the window's
// top) left of the divider: a pixel whose luminance is off the band's ground (its median) by more than 0.12.
// One JSON object per line: {"i": index, "w": image width px, "divider": px or null, "button": px or null}.
import CoreGraphics
import Foundation
import ImageIO

let args = CommandLine.arguments
guard args.count == 6, let windowW = Double(args[2]), let bandTop = Double(args[3]), let bandBottom = Double(args[4]),
      let probeY = Double(args[5]) else {
    FileHandle.standardError.write("usage: top-right-divider-lag-frames DIR WINDOW_W_PT BAND_TOP_PT BAND_BOTTOM_PT PROBE_Y_PT\n".data(using: .utf8)!)
    exit(2)
}
let dir = URL(fileURLWithPath: args[1])
let names = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
    .filter { $0.hasPrefix("frame-") && $0.hasSuffix(".jpg") }.sorted()

func rgba(_ image: CGImage) -> (bytes: [UInt8], width: Int, height: Int) {
    let width = image.width, height = image.height
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    let space = CGColorSpaceCreateDeviceRGB()
    bytes.withUnsafeMutableBytes { raw in
        let context = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    }
    return (bytes, width, height)
}

for name in names {
    let index = Int(name.dropFirst("frame-".count).dropLast(".jpg".count)) ?? -1
    guard let source = CGImageSourceCreateWithURL(dir.appendingPathComponent(name) as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
        print("{\"i\": \(index), \"divider\": null, \"button\": null}")
        continue
    }
    let (px, width, height) = rgba(image)
    let scale = Double(width) / windowW
    func at(_ x: Int, _ y: Int) -> (r: Double, g: Double, b: Double) {
        let o = (y * width + x) * 4
        return (Double(px[o]) / 255, Double(px[o + 1]) / 255, Double(px[o + 2]) / 255)
    }
    func luma(_ c: (r: Double, g: Double, b: Double)) -> Double { 0.2126 * c.r + 0.7152 * c.g + 0.0722 * c.b }
    // CGContext rows run bottom-up: row 0 of the bitmap is the image's top for a drawn CGImage in this context.
    let probeRow = min(height - 1, max(0, Int(probeY * scale)))
    var divider: Int?
    for x in 0..<width {
        let c = at(x, probeRow)
        if c.r > 0.7, c.g < 0.35, c.b > 0.7 { divider = x; break }
    }
    var button: Int?
    if let divider {
        let top = max(0, Int(bandTop * scale)), bottom = min(height - 1, Int(bandBottom * scale))
        let end = max(0, divider - Int(2 * scale))
        if bottom > top, end > 0 {
            var samples: [Double] = []
            for y in stride(from: top, to: bottom, by: 2) { for x in stride(from: 0, to: end, by: 7) { samples.append(luma(at(x, y))) } }
            samples.sort()
            let ground = samples.isEmpty ? 0 : samples[samples.count / 2]
            columns: for x in stride(from: end - 1, through: 0, by: -1) {
                for y in top..<bottom where abs(luma(at(x, y)) - ground) > 0.12 {
                    button = x
                    break columns
                }
            }
        }
    }
    print("{\"i\": \(index), \"w\": \(width), \"divider\": \(divider.map(String.init) ?? "null"), \"button\": \(button.map(String.init) ?? "null")}")
}
