// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Foundation
import os
@preconcurrency import ScreenCaptureKit

/// A ScreenCaptureKit still of the iPhone Mirroring window. It works while the app is hidden or behind
/// other windows (measured 2026-12-10, macOS 27: a hidden window captured in 64-70 ms after the first).
/// Blocks the calling thread (the worker's control thread, never main) for at most `deadline`.
enum MirroringWindowCapture {
    struct Failure: Error, CustomStringConvertible, Equatable {
        var description: String
        init(_ description: String) { self.description = description }
    }

    static let deadline: TimeInterval = 10

    static func image(window: CGWindowID) -> Result<CGImage, Failure> {
        let box = OSAllocatedUnfairLock<Result<CGImage, Failure>?>(initialState: nil)
        let done = DispatchSemaphore(value: 0)
        // task-owner: one capture; this thread waits for it below, bounded by `deadline`.
        Task.detached(priority: .userInitiated) {
            let result: Result<CGImage, Failure>
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                if let found = content.windows.first(where: { $0.windowID == window }) {
                    let filter = SCContentFilter(desktopIndependentWindow: found)
                    let configuration = SCStreamConfiguration()
                    configuration.width = Int(filter.contentRect.width * CGFloat(filter.pointPixelScale))
                    configuration.height = Int(filter.contentRect.height * CGFloat(filter.pointPixelScale))
                    configuration.showsCursor = false
                    configuration.ignoreShadowsSingleWindow = true
                    result = .success(try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration))
                } else {
                    result = .failure(Failure("the iPhone Mirroring window is not capturable"))
                }
            } catch {
                result = .failure(Failure("capture failed: \(error)"))
            }
            box.withLock { $0 = result }
            done.signal()
        }
        guard done.wait(timeout: .now() + deadline) == .success, let result = box.withLock({ $0 }) else {
            return .failure(Failure("the capture did not finish in time"))
        }
        return result
    }

    /// The bounding box of the image's opaque pixels (alpha > 80%), in pixels, top-left origin: the
    /// phone's screen, since the window around it is transparent. nil for an image with no alpha.
    static func opaqueBounds(_ image: CGImage) -> CGRect? {
        let width = image.width, height = image.height
        guard width > 0, height > 0 else { return nil }
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        return opaqueBounds(alpha: { x, y in pixels[(y * width + x) * 4 + 3] }, width: width, height: height)
    }

    /// The opaque box of a `width` x `height` alpha map (row 0 at the top).
    static func opaqueBounds(alpha: (Int, Int) -> UInt8, width: Int, height: Int) -> CGRect? {
        var minX = Int.max, minY = Int.max, maxX = -1, maxY = -1
        for y in 0..<height {
            for x in 0..<width where alpha(x, y) > 204 {
                minX = min(minX, x); maxX = max(maxX, x)
                minY = min(minY, y); maxY = max(maxY, y)
            }
        }
        guard maxX >= minX, maxY >= minY else { return nil }
        return CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
    }
}
