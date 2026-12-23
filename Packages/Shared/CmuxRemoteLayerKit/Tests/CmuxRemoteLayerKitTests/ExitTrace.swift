import Darwin
import Foundation

/// Scratch only: says who ends the test process.
enum ExitTrace {
    static func dump(_ what: String) {
        var frames = [UnsafeMutableRawPointer?](repeating: nil, count: 64)
        let count = backtrace(&frames, 64)
        FileHandle.standardError.write(Data("EXIT-TRACE \(what) main \(pthread_main_np())\n".utf8))
        backtrace_symbols_fd(&frames, count, 2)
        FileHandle.standardError.write(Data("EXIT-TRACE end\n".utf8))
    }
    static let on: Bool = {
        atexit { ExitTrace.dump("exit") }
        for number in [SIGSEGV, SIGBUS, SIGILL, SIGTRAP, SIGABRT, SIGTERM, SIGPIPE] {
            signal(number) { got in ExitTrace.dump("signal \(got)"); signal(got, SIG_DFL); raise(got) }
        }
        return true
    }()
}
