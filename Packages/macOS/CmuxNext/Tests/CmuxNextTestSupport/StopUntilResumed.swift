public import Darwin
import Foundation

/// `kill(pid, SIGSTOP)` for a daemon that has to stop answering, undone also when this test process ends first.
///
/// The test resumes it with SIGCONT as usual. A test that is killed, crashes or is cancelled meanwhile cannot, and a
/// stopped daemon neither sees that its test is gone nor acts on a SIGTERM: one stayed for a day. So a small shell
/// waits on a pipe only this process holds open and sends SIGCONT when it closes, however this process ends.
///
/// - Returns: what `kill` returned; -1 when the shell could not start (nothing is stopped then).
@discardableResult
public nonisolated func stopUntilResumed(_ pid: pid_t) -> Int32 {
    let pipe = Pipe()
    // No other child of this process may keep the pipe open.
    _ = fcntl(pipe.fileHandleForWriting.fileDescriptor, F_SETFD, FD_CLOEXEC)
    let resumer = Process()
    resumer.executableURL = URL(fileURLWithPath: "/bin/sh")
    resumer.arguments = ["-c", "read -r _; kill -CONT \(pid)"]
    resumer.environment = [:]
    resumer.standardInput = pipe
    resumer.standardOutput = FileHandle.nullDevice
    resumer.standardError = FileHandle.nullDevice
    guard (try? resumer.run()) != nil else { return -1 }
    // Open until this process ends.
    _ = Unmanaged.passRetained(pipe)
    return kill(pid, SIGSTOP)
}
