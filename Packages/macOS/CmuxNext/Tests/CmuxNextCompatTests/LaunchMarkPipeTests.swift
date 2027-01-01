#if os(Linux)
import CmuxNextCompat
import Glibc
import Testing

struct LaunchMarkPipeTests {
    @Test func inheritedPipeReceivesOneNonblockingLine() throws {
        var descriptors: [Int32] = [-1, -1]
        try #require(pipe(&descriptors) == 0)
        let reader = descriptors[0], writer = descriptors[1]
        defer {
            close(reader)
            close(writer)
        }
        try #require(fcntl(reader, F_SETFL, O_NONBLOCK) == 0)
        let sink = LaunchMarkSink(environment: [LaunchMarkSink.environmentKey: String(writer)])
        try #require(sink.isActive)
        let status = fcntl(writer, F_GETFL)
        let flags = fcntl(writer, F_GETFD)
        #expect(status >= 0 && status & O_NONBLOCK != 0)
        #expect(flags >= 0 && flags & FD_CLOEXEC != 0)
        sink.write(name: "main_start", ms: 12.5)
        var bytes = [UInt8](repeating: 0, count: 64)
        let count = read(reader, &bytes, bytes.count)
        try #require(count > 0)
        #expect(String(decoding: bytes.prefix(count), as: UTF8.self) == "main_start 12.5\n")
    }
}
#endif
