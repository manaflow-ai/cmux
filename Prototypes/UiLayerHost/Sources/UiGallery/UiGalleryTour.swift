import AppKit
import AVFoundation
import Foundation
import UiShellShootKit

// `cmux-ui-gallery --tour DIR [--appearance light|dark] [--size WxH] [--seconds 1.5]`: the gallery cycling through
// every state, as a person clicking down its sidebar would see it. Each step selects the next state in the real
// gallery window, then draws the gallery window and the state's own window side by side into one 1920×1080 frame.
// DIR gets frame-NNN.png per state and tour.mp4 (H.264, each state held --seconds). Frames come from cacheDisplay,
// like --shoot, so no Screen Recording permission is needed and it runs on a fleet display Mac.

@MainActor
enum UiGalleryTour {
    static let canvas = NSSize(width: 1920, height: 1080)

    static func run(model: UiGalleryModel, window: NSWindow, output: URL, seconds: Double) throws -> Int {
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let movie = output.appending(path: "tour.mp4")
        try? FileManager.default.removeItem(at: movie)
        let writer = try AVAssetWriter(outputURL: movie, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: Int(canvas.width),
            AVVideoHeightKey: Int(canvas.height),
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
            kCVPixelBufferWidthKey as String: Int(canvas.width),
            kCVPixelBufferHeightKey as String: Int(canvas.height),
        ])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? UiShellShootError.noBitmap }
        writer.startSession(atSourceTime: .zero)

        var index = 0
        var visited = Set<String>()
        // Rows a segment-variant scene learns when it opens appear under it, so the walk re-reads the list each step.
        while let next = model.sections.flatMap(\.entries).first(where: { !visited.contains($0.id) }) {
            visited.insert(next.id)
            try autoreleasepool {
                model.selection = next.id
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.4))
                guard let frame = compose(gallery: window, state: model.openedWindows.first, title: next.id) else { return }
                let file = output.appending(path: String(format: "frame-%03d.png", index))
                if let tiff = frame.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
                   let png = rep.representation(using: .png, properties: [:]) {
                    try png.write(to: file, options: .atomic)
                }
                if let buffer = pixelBuffer(frame, pool: adaptor.pixelBufferPool) {
                    while !input.isReadyForMoreMediaData { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01)) }
                    adaptor.append(buffer, withPresentationTime: CMTime(seconds: Double(index) * seconds, preferredTimescale: 600))
                }
                print("ui-gallery: tour \(index) \(next.id)")
                index += 1
            }
        }
        model.closeOpened()
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(seconds: Double(index) * seconds, preferredTimescale: 600))
        var finished = false
        writer.finishWriting { finished = true }
        while !finished { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05)) }
        if writer.status != .completed { throw writer.error ?? UiShellShootError.noBitmap }
        return index
    }

    /// The gallery window on the left, the state's window on the right, each scaled to fit, the state's ID on top.
    static func compose(gallery: NSWindow, state: NSWindow?, title: String) -> NSImage? {
        guard let left = image(of: gallery) else { return nil }
        let right = state.flatMap(image(of:))
        let frame = NSImage(size: canvas)
        frame.lockFocus()
        NSColor(calibratedWhite: 0.12, alpha: 1).setFill()
        NSRect(origin: .zero, size: canvas).fill()
        let margin: CGFloat = 40, top: CGFloat = 80
        let height = canvas.height - top - margin
        let leftWidth = min(canvas.width * 0.42, left.size.width * height / max(1, left.size.height))
        draw(left, in: NSRect(x: margin, y: margin, width: leftWidth, height: height))
        if let right {
            let x = margin * 2 + leftWidth
            draw(right, in: NSRect(x: x, y: margin, width: canvas.width - x - margin, height: height))
        }
        let label = NSAttributedString(string: "cmux UI Gallery — \(title)", attributes: [
            .font: NSFont.systemFont(ofSize: 30, weight: .semibold), .foregroundColor: NSColor.white,
        ])
        label.draw(at: NSPoint(x: margin, y: canvas.height - top + 22))
        frame.unlockFocus()
        return frame
    }

    /// `image` scaled to fit `box`, centered, aspect kept.
    private static func draw(_ image: NSImage, in box: NSRect) {
        let scale = min(box.width / max(1, image.size.width), box.height / max(1, image.size.height), 1)
        let size = NSSize(width: image.size.width * scale, height: image.size.height * scale)
        let rect = NSRect(x: box.midX - size.width / 2, y: box.midY - size.height / 2, width: size.width, height: size.height)
        image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
    }

    /// A window's content as an opaque image, the way --shoot draws it.
    private static func image(of window: NSWindow) -> NSImage? {
        let file = FileManager.default.temporaryDirectory.appending(path: "ui-gallery-tour-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: file) }
        guard (try? UiShellShooter.snapshot(window, to: file)) != nil, let image = NSImage(contentsOf: file) else { return nil }
        return image
    }

    private static func pixelBuffer(_ image: NSImage, pool: CVPixelBufferPool?) -> CVPixelBuffer? {
        var made: CVPixelBuffer?
        if let pool {
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made)
        } else {
            CVPixelBufferCreate(nil, Int(canvas.width), Int(canvas.height), kCVPixelFormatType_32ARGB, nil, &made)
        }
        guard let buffer = made, let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: Int(canvas.width),
                                      height: Int(canvas.height), bitsPerComponent: 8,
                                      bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue) else { return nil }
        context.draw(cg, in: CGRect(origin: .zero, size: canvas))
        return buffer
    }
}
