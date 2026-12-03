import Foundation

/// The `adb` operations agents need beside the gRPC screen/input channel.
public struct AndroidDebugBridge: Sendable {
    public struct CommandError: Error, CustomStringConvertible, Equatable {
        public var status: Int32
        public var output: String
        public var description: String { "adb exited with status \(status): \(output)" }
    }

    public let sdk: AndroidSDK
    public let serial: String

    public init(sdk: AndroidSDK, serial: String) {
        self.sdk = sdk
        self.serial = serial
    }

    /// Runs `adb -s <serial> <arguments>` and returns stdout. The child is terminated when
    /// `timeout` elapses or the calling task is cancelled.
    public func run(_ arguments: [String], timeout: Duration = .seconds(30)) async throws -> Data {
        let process = Process()
        process.executableURL = sdk.adbURL
        process.arguments = ["-s", serial] + arguments
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        let exit = ProcessExit()
        process.terminationHandler = { _ in exit.signal() }
        try process.run()

        let output = AsyncDataCollector(handle: stdout.fileHandleForReading)
        let errors = AsyncDataCollector(handle: stderr.fileHandleForReading)
        let finished = await withTaskCancellationHandler {
            await withTaskGroup(of: Bool.self) { group in
                group.addTask { await exit.wait(); return true }
                group.addTask {
                    try? await Task.sleep(for: timeout)
                    return false
                }
                let first = await group.next() ?? false
                // Unblock the exit waiter before the group drains its children: a child that
                // ignores SIGTERM must not keep the caller waiting past its timeout.
                if !first {
                    Self.terminateEscalating(process)
                    exit.signal()
                }
                group.cancelAll()
                return first
            }
        } onCancel: {
            Self.terminateEscalating(process)
            exit.signal()
        }
        // Cancellation wins over the deadline: when both happen, the timer child may finish
        // first, but the caller asked to stop and must see `CancellationError`.
        try Task.checkCancellation()
        if !finished {
            throw CommandError(status: -1, output: "timed out after \(timeout)")
        }
        let data = await output.finish()
        if process.terminationStatus != 0 {
            let message = String(decoding: await errors.finish(), as: UTF8.self)
            throw CommandError(status: process.terminationStatus, output: message.isEmpty ? String(decoding: data, as: UTF8.self) : message)
        }
        return data
    }

    /// SIGTERM now, SIGKILL after `grace` if the child is still running. Never blocks.
    static func terminateEscalating(_ process: Process, grace: TimeInterval = 1) {
        guard process.isRunning else { return }
        process.terminate()
        DispatchQueue.global().asyncAfter(deadline: .now() + grace) {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
    }

    /// The current UI hierarchy as uiautomator XML (labels, resource ids and pixel bounds).
    public func uiHierarchyXML() async throws -> String {
        let data = try await run(["exec-out", "uiautomator", "dump", "/dev/tty"])
        var text = String(decoding: data, as: UTF8.self)
        // uiautomator appends a diagnostic after the closing tag. Strip it there, never from
        // inside the document, where an element label could contain the same words.
        if let close = text.range(of: "</hierarchy>", options: .backwards) {
            text = String(text[..<close.upperBound])
        } else if let range = text.range(of: "UI hierchary dumped to:") ?? text.range(of: "UI hierarchy dumped to:") {
            // A self-closing root has no end tag to anchor on.
            text = String(text[..<range.lowerBound])
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Installs (or replaces) an APK.
    public func install(apk: URL) async throws -> String {
        String(decoding: try await run(["install", "-r", "-t", apk.path], timeout: .seconds(300)), as: UTF8.self)
    }

    /// Package name and activity currently in the foreground, e.g. `com.example/.MainActivity`.
    public func foregroundActivity() async throws -> String? {
        let text = String(decoding: try await run(["shell", "dumpsys", "activity", "activities"]), as: UTF8.self)
        for line in text.split(whereSeparator: \.isNewline) where line.contains("topResumedActivity") || line.contains("mResumedActivity") {
            if let token = line.split(separator: " ").first(where: { $0.contains("/") }) {
                return String(token)
            }
        }
        return nil
    }

    /// Asks the emulator to shut down cleanly.
    public func killEmulator(timeout: Duration = .seconds(10)) async throws {
        _ = try await run(["emu", "kill"], timeout: timeout)
    }

    /// Blocking variant for app termination, when there is no run loop left to await on.
    /// Returns false if adb could not deliver the request within `timeout`.
    @discardableResult
    public func killEmulatorBlocking(timeout: TimeInterval = 2) -> Bool {
        let process = Process()
        process.executableURL = sdk.adbURL
        process.arguments = ["-s", serial, "emu", "kill"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        guard (try? process.run()) != nil else { return false }
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            // Give SIGTERM a moment, then make sure a hung adb cannot outlive the app.
            if exited.wait(timeout: .now() + 0.5) == .timedOut, process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
            return false
        }
        return process.terminationStatus == 0
    }
}

/// One-shot signal for a child process's termination handler.
final class ProcessExit: @unchecked Sendable {
    private let lock = NSLock()
    private var exited = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func signal() {
        lock.lock()
        exited = true
        let pending = waiters
        waiters = []
        lock.unlock()
        pending.forEach { $0.resume() }
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if exited {
                lock.unlock()
                continuation.resume()
            } else {
                waiters.append(continuation)
                lock.unlock()
            }
        }
    }
}

/// Drains a pipe concurrently so large outputs never deadlock the child.
final class AsyncDataCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private let done = DispatchSemaphore(value: 0)

    init(handle: FileHandle) {
        DispatchQueue.global().async { [self] in
            let all = handle.readDataToEndOfFile()
            lock.lock()
            data = all
            lock.unlock()
            done.signal()
        }
    }

    func finish() async -> Data {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async { [self] in
                done.wait()
                lock.lock()
                let result = data
                lock.unlock()
                continuation.resume(returning: result)
            }
        }
    }
}
