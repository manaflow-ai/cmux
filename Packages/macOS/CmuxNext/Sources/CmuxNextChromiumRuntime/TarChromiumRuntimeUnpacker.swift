import Dispatch
public import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Lists and extracts a pack with the system `tar` (bsdtar: it reads xz and
/// refuses absolute paths and `..` by itself; the installer checks again).
public struct TarChromiumRuntimeUnpacker: ChromiumRuntimeUnpacking {
    /// The tar executable.
    public var tool: URL

    /// Creates an unpacker.
    ///
    /// - Parameter tool: The tar to run; `/usr/bin/tar` by default.
    public init(tool: URL = URL(filePath: "/usr/bin/tar")) {
        self.tool = tool
    }

    public func entries(of archive: URL) async throws(ChromiumRuntimeInstallError) -> [String] {
        let output = try await run(["-tf", archive.path])
        return output.split(separator: "\n").map(String.init)
    }

    public func unpack(_ archive: URL, into directory: URL) async throws(ChromiumRuntimeInstallError) {
        _ = try await run(["-xf", archive.path, "-C", directory.path, "--no-same-owner"])
    }

    @concurrent private func run(_ arguments: [String]) async throws(ChromiumRuntimeInstallError) -> String {
        let tool = tool
        let (exits, exited) = AsyncStream.makeStream(of: Int32.self, bufferingPolicy: .bufferingNewest(1))
        let readResult: Result<Data, ChromiumRuntimeInstallError> = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                process.executableURL = tool
                process.arguments = arguments
                let pipe = Pipe()
                process.standardOutput = pipe
                process.standardError = pipe
                process.standardInput = FileHandle.nullDevice
                process.terminationHandler = { finished in
                    exited.yield(finished.terminationStatus)
                    exited.finish()
                }
                do {
                    try process.run()
                } catch {
                    process.terminationHandler = nil
                    exited.finish()
                    try? pipe.fileHandleForWriting.close()
                    try? pipe.fileHandleForReading.close()
                    continuation.resume(returning: .failure(.unpack(error.localizedDescription)))
                    return
                }
                try? pipe.fileHandleForWriting.close()
                // Drain the pipe on this dispatch thread, so a long listing cannot fill
                // the pipe and stall tar or hold a Swift cooperative pool thread.
                let data = readAll(pipe.fileHandleForReading.fileDescriptor)
                try? pipe.fileHandleForReading.close()
                continuation.resume(returning: .success(data))
            }
        }
        let data = try readResult.get()
        var status: Int32 = -1
        for await code in exits { status = code }
        let output = String(decoding: data, as: UTF8.self)
        guard status == 0 else { throw .unpack(output.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return output
    }
}

/// Reads `descriptor` to its end (a blocking read on a detached task).
private func readAll(_ descriptor: Int32) -> Data {
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 64 * 1024)
    // wakeup-allow: a blocking read on a detached task; it ends at EOF (0) or on a read error.
    while true {
        let count = buffer.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
        if count > 0 { data.append(contentsOf: buffer[0..<count]); continue }
        if count < 0, errno == EINTR { continue }
        return data
    }
}
