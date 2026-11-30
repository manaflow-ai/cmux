import Foundation
#if canImport(os)
import os
#endif

/// `cmux-home-rules-call` (cmux-home-rules `src/bin`) as ``HomeChatRules``' caller when no app hands one in:
/// the package tests' Rust, one long-lived process per caller, a line per request and per answer.
enum HomeRulesProcess {
    static func caller() -> HomeChatRules.Caller? {
        #if os(macOS) || os(Linux)
        guard let path = binary() else {
            FileHandle.standardError.write(Data(
                "HomeChatRules: no caller given and no cmux-home-rules-call (cargo build -p cmux-home-rules --bin cmux-home-rules-call, or set CMUX_HOME_RULES_CALL)\n".utf8))
            return nil
        }
        let pipe = OSAllocatedUnfairLock(uncheckedState: Pipe(path: path))
        return { op, json in try pipe.withLockUnchecked { try $0.ask(op, json) } }
        #else
        return nil
        #endif
    }

    #if os(macOS) || os(Linux)
    private static func binary() -> String? {
        let environment = ProcessInfo.processInfo.environment
        let files = FileManager.default
        if let path = environment["CMUX_HOME_RULES_CALL"], files.isExecutableFile(atPath: path) { return path }
        var targets: [URL] = environment["CARGO_TARGET_DIR"].map { [URL(fileURLWithPath: $0)] } ?? []
        var directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        while directory.path != "/" {
            targets.append(directory.appendingPathComponent("cmux-tui/target"))
            directory = directory.deletingLastPathComponent()
        }
        for target in targets {
            for profile in ["debug", "release"] {
                let path = target.appendingPathComponent(profile).appendingPathComponent("cmux-home-rules-call").path
                if files.isExecutableFile(atPath: path) { return path }
            }
        }
        return nil
    }

    struct Failure: Error, CustomStringConvertible { var description: String }

    /// The child process and its unread output. One lock (``fallback()``) serializes every ask.
    private struct Pipe {
        private let process = Process()
        private let input = Foundation.Pipe()
        private let output = Foundation.Pipe()
        private var buffer = Data()
        private var started = false

        init(path: String) {
            process.executableURL = URL(fileURLWithPath: path)
            process.standardInput = input
            process.standardOutput = output
        }

        mutating func ask(_ op: String, _ json: String) throws -> String {
            if !started {
                try process.run()
                started = true
            }
            input.fileHandleForWriting.write(Data("\(op)\t\(json)\n".utf8))
            let line = try readLine()
            if line.hasPrefix("ok\t") { return String(line.dropFirst(3)) }
            throw Failure(description: line.hasPrefix("err\t") ? String(line.dropFirst(4)) : "bad answer \(line)")
        }

        private mutating func readLine() throws -> String {
            while true {
                if let end = buffer.firstIndex(of: UInt8(ascii: "\n")) {
                    let line = String(decoding: buffer[buffer.startIndex..<end], as: UTF8.self)
                    buffer.removeSubrange(buffer.startIndex...end)
                    return line
                }
                let chunk = output.fileHandleForReading.availableData
                if chunk.isEmpty { throw Failure(description: "cmux-home-rules-call exited") }
                buffer.append(chunk)
            }
        }
    }
    #endif
}
