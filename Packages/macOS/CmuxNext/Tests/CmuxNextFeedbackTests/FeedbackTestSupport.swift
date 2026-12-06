import Foundation
import ImageIO
import UniformTypeIdentifiers
@testable import CmuxNextFeedback

/// The requests a fake transport received, and the status it answers with.
actor FeedbackRequestLog {
    private(set) var requests: [URLRequest] = []
    func record(_ request: URLRequest) { requests.append(request) }
}

nonisolated func httpResponse(_ status: Int) -> URLResponse {
    HTTPURLResponse(url: URL(fileURLWithPath: "/"), statusCode: status, httpVersion: nil, headerFields: nil) ?? URLResponse()
}

/// A transport that records each request and answers `status`.
nonisolated func recordingTransport(_ log: FeedbackRequestLog, status: Int = 200) -> FeedbackClient.Transport {
    { request in
        await log.record(request)
        return (Data(#"{"ok":true}"#.utf8), httpResponse(status))
    }
}

/// A fresh folder for one test's files.
func temporaryFolder() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("cmux-feedback-tests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// Writes a `width` x `height` PNG of noise (noise keeps it large, so downsampling has work to do).
func writePNG(named name: String, in folder: URL, width: Int, height: Int) throws -> URL {
    let url = folder.appendingPathComponent(name)
    let bytesPerRow = width * 4
    var pixels = [UInt8](repeating: 0, count: bytesPerRow * height)
    var seed: UInt32 = 2_166_136_261
    for index in pixels.indices {
        seed = seed &* 16_777_619 ^ UInt32(truncatingIfNeeded: index)
        pixels[index] = index % 4 == 3 ? 255 : UInt8(truncatingIfNeeded: seed >> 13)
    }
    let space = CGColorSpaceCreateDeviceRGB()
    let image = try pixels.withUnsafeMutableBytes { raw -> CGImage in
        guard let context = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: bytesPerRow, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let image = context.makeImage() else { throw CocoaError(.fileWriteUnknown) }
        return image
    }
    guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        throw CocoaError(.fileWriteUnknown)
    }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
    return url
}

extension Data {
    /// The body as text, for the text parts (an image part's bytes come out as replacement characters).
    var lossyText: String { String(decoding: self, as: UTF8.self) }
}

/// The value of the multipart text field `name` in `body`.
func multipartField(_ name: String, in body: String) -> String? {
    let marker = "Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n"
    guard let start = body.range(of: marker)?.upperBound, let end = body.range(of: "\r\n--", range: start..<body.endIndex)
    else { return nil }
    return String(body[start..<end.lowerBound])
}
