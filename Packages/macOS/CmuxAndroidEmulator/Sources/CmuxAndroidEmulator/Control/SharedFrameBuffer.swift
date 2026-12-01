import Darwin
import Foundation

/// A file-backed shared mapping the emulator writes RGBA frames into (`ImageTransport.MMAP`).
///
/// The gRPC stream then carries only frame metadata, so a frame costs one local memcpy
/// instead of megabytes of HTTP/2 framing and protobuf decoding.
final class SharedFrameBuffer: @unchecked Sendable {
    let url: URL
    let byteCount: Int
    private let fd: Int32
    private let base: UnsafeMutableRawPointer

    init(width: Int, height: Int, directory: URL = FileManager.default.temporaryDirectory) throws {
        byteCount = width * height * 4
        url = directory.appending(path: "cmux-android-frames-\(UUID().uuidString).rgba")
        fd = open(url.path, O_RDWR | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard ftruncate(fd, off_t(byteCount)) == 0,
              let mapped = mmap(nil, byteCount, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0),
              mapped != MAP_FAILED else {
            let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            close(fd)
            unlink(url.path)
            throw error
        }
        base = mapped
    }

    /// `file:///…` handle for `ImageTransport.handle`.
    var handle: String { url.absoluteString }

    /// Copies the current frame out of the mapping.
    func snapshot(byteCount requested: Int) -> Data {
        Data(bytes: base, count: min(requested, byteCount))
    }

    deinit {
        munmap(base, byteCount)
        close(fd)
        unlink(url.path)
    }
}
