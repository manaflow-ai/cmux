#if DEBUG && os(iOS)
import QuartzCore
import UIKit

/// `-cmux-mobile-launch-band-meter X,Y,W,H`: reads a band of the screen (points) at each display
/// link frame from launch for `duration` seconds, as the screen showed it
/// (`drawHierarchy(afterScreenUpdates: false)`: what was on screen then, animations included), and
/// writes one line per frame read to `Documents/launch-band-meter.txt` with what the band showed
/// (`LaunchBandRead`): placeholder bars, ink (text, icons), or nothing. A read costs about 20 ms on a
/// fleet simulator, so it reads about every other display frame (`gap=` and `cap=` on each line).
///
/// WorkspacesLaunchStatesUITests reads it for the first-load hand-off: from the first frame that
/// draws the page's placeholder rows to the rows, no frame may show an empty band (T42: six frames
/// in a row showed nothing, then the list's own placeholder rows faded in from white). A screenshot
/// loop in the test saw one frame in four to six, so a short blank passed most runs.
///
/// It never changes the app's views: it adds a 1 pt probe label at the window's corner that takes
/// no touches, whose value names the file (`file=`) and the counts so far.
@MainActor
final class LaunchBandMeter: NSObject {
    static let flag = "-cmux-mobile-launch-band-meter"
    /// The file, read by a UI test on the simulator from the probe's `file=`.
    static let fileURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("launch-band-meter.txt")
    /// How long it reads: the hand-off demo's three phases (2.5 s each) and the rows settling.
    static let duration: CFTimeInterval = 11
    /// The band is read at 2 pt a pixel, as the test's screenshots were.
    static let scale: CGFloat = 0.5

    private static var shared: LaunchBandMeter?
    private let band: CGRect
    private var link: CADisplayLink?
    private let handle: FileHandle?
    private let probe = UILabel(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
    private let start = CACurrentMediaTime()
    private var lastFrame: CFTimeInterval?
    private var frames = 0
    private var blanks = 0
    private var failedCaptures = 0
    private var done = false
    /// A frame drew placeholder bars: a blank after it is the blink, and its band is kept as a picture.
    private var drewBars = false
    private var keptBlank = false
    private var context: CGContext?
    private let width: Int
    private let height: Int

    /// Starts it when the launch arguments ask, with the band that follows the flag.
    static func startIfRequested() {
        guard shared == nil else { return }
        let arguments = CommandLine.arguments
        guard let index = arguments.firstIndex(of: flag) else { return }
        let numbers = index + 1 < arguments.count
            ? arguments[index + 1].split(separator: ",").compactMap { Double($0) } : []
        let band = numbers.count == 4
            ? CGRect(x: numbers[0], y: numbers[1], width: numbers[2], height: numbers[3])
            : CGRect(x: 20, y: 190, width: 360, height: 330)
        shared = LaunchBandMeter(band: band)
    }

    /// A demo's step, as a line in the file (`note=<label>`), so the timeline shows each phase.
    static func note(_ label: String) {
        guard let shared, !shared.done else { return }
        shared.write(String(format: "t=%.4f note=%@", CACurrentMediaTime() - shared.start, label))
    }

    private init(band: CGRect) {
        self.band = band
        width = max(1, Int(band.width * Self.scale))
        height = max(1, Int(band.height * Self.scale))
        let url = Self.fileURL
        FileManager.default.createFile(atPath: url.path, contents: nil)
        try? FileManager.default.removeItem(at: Self.firstBlankURL)
        handle = try? FileHandle(forWritingTo: url)
        super.init()
        context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        probe.isUserInteractionEnabled = false
        probe.alpha = 0.02
        probe.isAccessibilityElement = true
        probe.accessibilityIdentifier = "debug.launch-band"
        probe.accessibilityLabel = "launch band probe"
        write(String(format: "band=%.0f,%.0f,%.0f,%.0f scale=%.2f px=%dx%d", band.minX, band.minY, band.width, band.height,
                     Self.scale, width, height))
        updateProbe()
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    private var keyWindow: UIWindow? {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first { $0.isKeyWindow }
    }

    @objc private func tick(_ link: CADisplayLink) {
        guard let window = keyWindow else { return }
        if probe.window !== window { window.addSubview(probe) }
        let frameTime = link.timestamp - start
        let gap = lastFrame.map { (link.timestamp - $0) * 1000 } ?? 0
        lastFrame = link.timestamp
        let began = CACurrentMediaTime()
        let read = capture(window)
        let cost = (CACurrentMediaTime() - began) * 1000
        frames += 1
        if let read {
            if read.blank { blanks += 1 }
            if read.bars >= 3, !read.blank { drewBars = true }
            if read.blank, drewBars, !keptBlank {
                keptBlank = true
                keepBand(as: Self.firstBlankURL)
            }
            write(String(format: "t=%.4f gap=%.1f cap=%.1f bars=%d ink=%.4f bg=%d bar=%d%@", frameTime, gap, cost,
                         read.bars, read.ink, read.background, read.barLuma, read.blank ? " BLANK" : ""))
        } else {
            failedCaptures += 1
            write(String(format: "t=%.4f gap=%.1f cap=%.1f unread", frameTime, gap, cost))
        }
        if frameTime >= Self.duration {
            done = true
            link.invalidate()
            self.link = nil
            write(String(format: "t=%.4f done frames=%d blanks=%d unread=%d", frameTime, frames, blanks, failedCaptures))
        }
        // The probe's value changes a few times a second, not every frame.
        if done || frames % 15 == 0 { updateProbe() }
    }

    /// The band as the screen shows it, read by `LaunchBandRead`.
    private func capture(_ window: UIWindow) -> LaunchBandRead? {
        guard let context, let data = context.data else { return nil }
        context.saveGState()
        defer { context.restoreGState() }
        context.clear(CGRect(x: 0, y: 0, width: width, height: height))
        // UIKit's coordinates: the band's top-left at the bitmap's top-left, 2 pt a pixel.
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: Self.scale, y: -Self.scale)
        context.translateBy(x: -band.minX, y: -band.minY)
        UIGraphicsPushContext(context)
        let drawn = window.drawHierarchy(in: window.bounds, afterScreenUpdates: false)
        UIGraphicsPopContext()
        guard drawn else { return nil }
        let px = UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: width * height * 4)
        return LaunchBandRead(px, width: width, height: height)
    }

    /// The first blank frame's band after placeholder bars were drawn (WorkspacesLaunchStatesUITests attaches it).
    static let firstBlankURL = fileURL.deletingLastPathComponent().appendingPathComponent("launch-band-first-blank.png")

    private func keepBand(as url: URL) {
        guard let image = context?.makeImage(), let data = UIImage(cgImage: image).pngData() else { return }
        try? data.write(to: url)
    }

    private func updateProbe() {
        let path = Self.fileURL.path.replacingOccurrences(of: " ", with: "%20")
        probe.accessibilityValue = "frames=\(frames) blanks=\(blanks) unread=\(failedCaptures) done=\(done ? 1 : 0) file=\(path)"
    }

    /// A failed write (a full disk) drops the line: `FileHandle.write(_:)` raises there.
    private func write(_ line: String) {
        try? handle?.write(contentsOf: Data((line + "\n").utf8))
    }
}

/// What one frame of the band shows, by WorkspacesLaunchStatesUITests' rule. A pixel is luma
/// 0.299 R + 0.587 G + 0.114 B, compared with the band's background (its most common luma). A bar
/// pixel is neutral (channels within 14 of each other) and 4 to 60 luma from the background: a
/// placeholder bar, light or dark. A bar row is a pixel row at least 15% bar pixels; a bar is 2 or
/// more bar rows in a run (4 pt). Ink is a pixel more than 60 luma from the background (text,
/// icons). Placeholder rows show when there are 3 or more bars; rows show when ink is 0.3% of the
/// band or more. A frame with neither shows nothing in the band: the blink. A bar drawn at under
/// a third of its opacity (a row fading in from transparent) is under 4 luma on light and reads as
/// nothing, as it looks.
struct LaunchBandRead {
    var bars = 0
    var ink = 0.0
    var background = 0
    /// The mean luma of the bar pixels (-1 with none).
    var barLuma = -1
    var blank: Bool { bars < 3 && ink < 0.003 }

    init(_ px: UnsafeBufferPointer<UInt8>, width: Int, height: Int) {
        let count = width * height
        guard count > 0, px.count >= count * 4 else { return }
        var hist = [Int](repeating: 0, count: 256)
        var luma = [Int](repeating: 0, count: count)
        for i in 0..<count {
            let l = (Int(px[i * 4]) * 299 + Int(px[i * 4 + 1]) * 587 + Int(px[i * 4 + 2]) * 114) / 1000
            luma[i] = l
            hist[l] += 1
        }
        let background = hist.indices.max { hist[$0] < hist[$1] } ?? 0
        var ink = 0, bars = 0, run = 0, barSum = 0, barCount = 0
        for y in 0..<height {
            var barPixels = 0
            for x in 0..<width {
                let i = y * width + x
                let d = abs(luma[i] - background)
                if d > 60 { ink += 1; continue }
                let r = Int(px[i * 4]), g = Int(px[i * 4 + 1]), b = Int(px[i * 4 + 2])
                if d >= 4, max(r, g, b) - min(r, g, b) <= 14 { barPixels += 1; barSum += luma[i]; barCount += 1 }
            }
            if barPixels * 100 >= width * 15 {
                run += 1
            } else {
                if run >= 2 { bars += 1 }
                run = 0
            }
        }
        if run >= 2 { bars += 1 }
        self.bars = bars
        self.ink = Double(ink) / Double(count)
        self.background = background
        self.barLuma = barCount == 0 ? -1 : barSum / barCount
    }
}
#endif
