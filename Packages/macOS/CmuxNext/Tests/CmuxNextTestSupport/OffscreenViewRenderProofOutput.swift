public import AppKit
public import CoreGraphics
public import Foundation

/// Single mathematical assertion recorded in an offscreen render proof manifest.
public struct OffscreenProofAssertion: Equatable, Sendable, Codable {
    public let name: String
    public let passed: Bool
    public let expected: String
    public let actual: String
    public let unit: String?

    public init(name: String, passed: Bool, expected: String, actual: String, unit: String? = nil) {
        self.name = name
        self.passed = passed
        self.expected = expected
        self.actual = actual
        self.unit = unit
    }
}

/// Single rendered image entry recorded in an offscreen render proof manifest.
public struct OffscreenProofRender: Equatable, Sendable, Codable {
    public let label: String
    public let appearance: String
    public let path: String
    public let widthPx: Int
    public let heightPx: Int
    public let scale: Double
    public let inkRatio: Double
    public let nonEmptyPixels: Int

    public init(label: String, appearance: String, path: String, widthPx: Int, heightPx: Int,
                scale: Double, inkRatio: Double, nonEmptyPixels: Int) {
        self.label = label
        self.appearance = appearance
        self.path = path
        self.widthPx = widthPx
        self.heightPx = heightPx
        self.scale = scale
        self.inkRatio = inkRatio
        self.nonEmptyPixels = nonEmptyPixels
    }
}

/// Structured proof manifest matching the `cmux.math_proof.v1` schema (`assertions` + `renders`).
public struct OffscreenProofManifest: Equatable, Sendable, Codable {
    public let schema: String
    public let suite: String
    public let generatedAt: String
    public let assertions: [OffscreenProofAssertion]
    public let renders: [OffscreenProofRender]

    public init(
        schema: String = "cmux.math_proof.v1",
        suite: String,
        generatedAt: String = ISO8601DateFormatter().string(from: Date()),
        assertions: [OffscreenProofAssertion],
        renders: [OffscreenProofRender]
    ) {
        self.schema = schema
        self.suite = suite
        self.generatedAt = generatedAt
        self.assertions = assertions
        self.renders = renders
    }
}

/// Optional proof artifact sink activated when `CMUX_OFFSCREEN_PROOF_DIR` is set in the environment.
@MainActor
public final class OffscreenProofSession {
    public static let envVar = "CMUX_OFFSCREEN_PROOF_DIR"

    public let directory: URL?
    public let suite: String
    public private(set) var assertions: [OffscreenProofAssertion] = []
    public private(set) var renders: [OffscreenProofRender] = []

    public init(suite: String, directory: URL? = nil) {
        self.suite = suite
        if let directory {
            self.directory = directory
        } else if let raw = ProcessInfo.processInfo.environment[Self.envVar], !raw.isEmpty {
            self.directory = URL(fileURLWithPath: raw, isDirectory: true)
        } else {
            self.directory = nil
        }
    }

    public func recordAssertion(name: String, passed: Bool, expected: String, actual: String, unit: String? = nil) {
        assertions.append(OffscreenProofAssertion(name: name, passed: passed, expected: expected, actual: actual, unit: unit))
    }

    @discardableResult
    public func saveRender(
        _ image: OffscreenRenderedImage,
        label: String,
        filename: String,
        ink: OffscreenInkMetrics
    ) throws -> URL? {
        guard let directory else { return nil }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(filename)
        try OffscreenViewRenderHarness.writePNG(image, to: url)
        renders.append(OffscreenProofRender(
            label: label, appearance: image.appearance.rawValue, path: url.path,
            widthPx: image.pixelsWide, heightPx: image.pixelsHigh, scale: Double(image.scale),
            inkRatio: ink.inkRatio, nonEmptyPixels: ink.nonEmptyPixelCount
        ))
        return url
    }

    @discardableResult
    public func saveContactSheet(
        before: OffscreenRenderedImage,
        after: OffscreenRenderedImage,
        channelTolerance: UInt8 = 2,
        filename: String
    ) throws -> URL? {
        guard let directory else { return nil }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(filename)
        try OffscreenViewRenderHarness.writeContactSheet(before: before, after: after,
                                                         channelTolerance: channelTolerance, to: url)
        return url
    }

    @discardableResult
    public func writeManifest(filename: String) throws -> URL? {
        guard let directory else { return nil }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(filename)
        let manifest = OffscreenProofManifest(suite: suite, assertions: assertions, renders: renders)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(manifest)
        try data.write(to: url, options: .atomic)
        return url
    }
}

extension OffscreenViewRenderHarness {
    public static func writePNG(_ image: OffscreenRenderedImage, to url: URL) throws {
        try writePNG(image.bitmap, to: url)
    }

    public static func writePNG(_ bitmap: NSBitmapImageRep, to url: URL) throws {
        guard let data = bitmap.representation(using: .png, properties: [:]) else {
            throw OffscreenRenderError.pngEncodingFailed
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    /// Generates a diff-highlight bitmap: dimmed grayscale of `after` with changed pixels highlighted in bright crimson.
    public static func renderDiffHighlight(
        before: OffscreenRenderedImage,
        after: OffscreenRenderedImage,
        channelTolerance: UInt8 = 2
    ) throws -> NSBitmapImageRep {
        let w = before.pixelsWide, h = before.pixelsHigh
        guard w == after.pixelsWide, h == after.pixelsHigh else {
            throw OffscreenRenderError.dimensionMismatch(before: CGSize(width: w, height: h),
                                                         after: CGSize(width: after.pixelsWide, height: after.pixelsHigh))
        }
        let bytesA = try rgbaBytes(of: before.bitmap)
        let bytesB = try rgbaBytes(of: after.bitmap)
        let tol = Int(channelTolerance)
        var out = [UInt8](repeating: 0, count: w * h * 4)

        for i in stride(from: 0, to: out.count, by: 4) {
            let dr = abs(Int(bytesA[i]) - Int(bytesB[i]))
            let dg = abs(Int(bytesA[i + 1]) - Int(bytesB[i + 1]))
            let db = abs(Int(bytesA[i + 2]) - Int(bytesB[i + 2]))
            let da = abs(Int(bytesA[i + 3]) - Int(bytesB[i + 3]))
            if max(max(dr, dg), max(db, da)) > tol {
                out[i] = 255
                out[i + 1] = 45
                out[i + 2] = 85
                out[i + 3] = 255
            } else {
                let luma = UInt8((Int(bytesB[i]) * 77 + Int(bytesB[i + 1]) * 150 + Int(bytesB[i + 2]) * 29) >> 9)
                out[i] = luma
                out[i + 1] = luma
                out[i + 2] = luma
                out[i + 3] = 255
            }
        }
        return try bitmapFromRGBA(out, width: w, height: h, scale: before.scale)
    }

    /// Writes a side-by-side `before | after | diff-highlight` contact-sheet PNG.
    public static func writeContactSheet(
        before: OffscreenRenderedImage,
        after: OffscreenRenderedImage,
        channelTolerance: UInt8 = 2,
        to url: URL
    ) throws {
        let w = before.pixelsWide, h = before.pixelsHigh
        guard w == after.pixelsWide, h == after.pixelsHigh else {
            throw OffscreenRenderError.dimensionMismatch(before: CGSize(width: w, height: h),
                                                         after: CGSize(width: after.pixelsWide, height: after.pixelsHigh))
        }
        let divider = 2
        let sheetW = w * 3 + divider * 2
        let bytesA = try rgbaBytes(of: before.bitmap)
        let bytesB = try rgbaBytes(of: after.bitmap)
        let diffRep = try renderDiffHighlight(before: before, after: after, channelTolerance: channelTolerance)
        let bytesD = try rgbaBytes(of: diffRep)
        var sheet = [UInt8](repeating: 0, count: sheetW * h * 4)

        for y in 0 ..< h {
            let srcRow = y * w * 4
            let dstRow = y * sheetW * 4
            for x in 0 ..< w {
                let s = srcRow + x * 4
                let p0 = dstRow + x * 4
                let p1 = dstRow + (w + divider + x) * 4
                let p2 = dstRow + ((w + divider) * 2 + x) * 4
                for c in 0 ..< 4 {
                    sheet[p0 + c] = bytesA[s + c]
                    sheet[p1 + c] = bytesB[s + c]
                    sheet[p2 + c] = bytesD[s + c]
                }
            }
            for dx in 0 ..< divider {
                for baseX in [w + dx, w * 2 + divider + dx] {
                    let d = dstRow + baseX * 4
                    sheet[d] = 128
                    sheet[d + 1] = 128
                    sheet[d + 2] = 128
                    sheet[d + 3] = 255
                }
            }
        }
        let sheetRep = try bitmapFromRGBA(sheet, width: sheetW, height: h, scale: before.scale)
        try writePNG(sheetRep, to: url)
    }
}
