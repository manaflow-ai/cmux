#if canImport(Darwin)
public import Darwin
#else
public import Glibc
#endif

/// Reads from a file descriptor, like `Darwin.read`, as a checked blocking call
/// (``assertBlockingAllowed(_:fileID:line:)``): a socket or pipe read waits for the peer.
///
/// - Parameters:
///   - descriptor: The descriptor to read.
///   - buffer: Where the bytes go.
///   - count: The most bytes to read.
///   - fileID: The calling code's `#fileID` (names the call site).
///   - line: The calling code's `#line`.
/// - Returns: What `read(2)` returns.
@inlinable
public func blockingRead(_ descriptor: Int32, _ buffer: UnsafeMutableRawPointer?, _ count: Int, fileID: StaticString = #fileID, line: UInt = #line) -> Int {
    return blockingCall(.socketRead, fileID: fileID, line: line) { read(descriptor, buffer, count) }
}

/// Writes to a file descriptor, like `Darwin.write`, as a checked blocking call
/// (``assertBlockingAllowed(_:fileID:line:)``): a socket or pipe write waits while the peer's
/// buffer is full.
///
/// - Parameters:
///   - descriptor: The descriptor to write.
///   - buffer: The bytes.
///   - count: How many bytes to write.
///   - fileID: The calling code's `#fileID`.
///   - line: The calling code's `#line`.
/// - Returns: What `write(2)` returns.
@inlinable
public func blockingWrite(_ descriptor: Int32, _ buffer: UnsafeRawPointer?, _ count: Int,
                          fileID: StaticString = #fileID, line: UInt = #line) -> Int {
    return blockingCall(.socketWrite, fileID: fileID, line: line) { write(descriptor, buffer, count) }
}
