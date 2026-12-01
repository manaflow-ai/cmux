import Foundation
import Darwin
import CmuxNextCompat

/// An anonymous (already unlinked) temp file.
final class TempOutput {
    let handle: FileHandle

    init() throws {
        var template = Array((Self.folder + "cmux-next-proc.XXXXXX").utf8CString)
        // The template array is never empty; without a base address mkstemp's failure path runs.
        let fd = template.withUnsafeMutableBufferPointer { buffer -> Int32 in
            guard let base = buffer.baseAddress else { errno = EINVAL; return -1 }
            return mkstemp(base)
        }
        guard fd >= 0 else { throw DaemonError.launchFailed("mkstemp: \(String(cString: strerror(errno)))") }
        template.withUnsafeBufferPointer { buffer in if let base = buffer.baseAddress { _ = unlink(base) } }
        handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    /// Reads the complete output by default. A tail capture bounds allocation before reading,
    /// preserving the CLI's final reply without materializing earlier progress lines.
    /// A folder of its own under `$TMPDIR`, made once: each file made and unlinked straight in `$TMPDIR` was two vnode
    /// events for every ``RetryWake`` watching a socket there (each an event handler run and a ledger record), once per
    /// process spawned. `$TMPDIR` itself when the folder cannot be made.
    static let folder: String = {
        let tmp = NSTemporaryDirectory()
        let folder = (tmp as NSString).appendingPathComponent("cmux-next-proc") + "/"
        if mkdir(folder, 0o700) == 0 { return folder }
        var isFolder: ObjCBool = false
        if errno == EEXIST, FileManager.checked.fileExists(atPath: folder, isDirectory: &isFolder), isFolder.boolValue { return folder }
        return tmp.hasSuffix("/") ? tmp : tmp + "/"
    }()

    func contents(tailBytes: Int? = nil) -> Data {
        let fd = handle.fileDescriptor
        let size = lseek(fd, 0, SEEK_END)
        guard size > 0 else { return Data() }
        // off_t is 64-bit, as Int is on every platform cmux runs on: exact.
        let byteCount = min(Int(clamping: size), tailBytes.map { max(0, $0) } ?? Int.max)
        guard byteCount > 0 else { return Data() }
        var data = Data(count: byteCount)
        let count = data.withUnsafeMutableBytes { pread(fd, $0.baseAddress, byteCount, size - off_t(byteCount)) }
        return count > 0 ? data.prefix(count) : Data()
    }
}
