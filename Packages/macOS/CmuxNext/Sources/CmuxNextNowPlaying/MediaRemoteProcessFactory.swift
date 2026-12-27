import CmuxNextCompat
import CmuxNextWakeups
import Foundation

/// Owned off-main process builder and launcher for ``MediaRemoteAdapterProcess``.
nonisolated struct MediaRemoteProcessFactory: Sendable {
    let perl: URL
    let script: URL
    let framework: URL
    let launcher: ProcessLauncher

    func makeCommand(arguments: [String]) -> Process {
        let once = Process()
        once.executableURL = perl
        once.arguments = [script.path, framework.path] + arguments
        once.standardInput = FileHandle.nullDevice
        once.standardOutput = FileHandle.nullDevice
        once.standardError = FileHandle.nullDevice
        return once
    }

    func makeStream(
        arguments: [String],
        batch: MainActorLineBatch<SystemNowPlayingFeed.Update>,
        onExit: @escaping @Sendable (TimeInterval) -> Void
    ) -> (process: Process, stdin: Pipe, stdout: Pipe) {
        let stream = Process()
        let (shell, watchedArgs) = MediaRemoteAdapterProcess.watched(perl, [script.path, framework.path] + arguments)
        stream.executableURL = shell
        stream.arguments = watchedArgs
        let stdin = Pipe()
        // Close-on-exec: only the stream gets the read end (as its stdin); a shell or helper cmux
        // spawns later must not inherit the write end and keep the pipe open past a crash.
        for handle in [stdin.fileHandleForWriting, stdin.fileHandleForReading] {
            _ = fcntl(handle.fileDescriptor, F_SETFD, FD_CLOEXEC)
        }
        stream.standardInput = stdin
        stream.standardError = FileHandle.nullDevice
        let stdout = Pipe()
        stream.standardOutput = stdout
        let splitter = AdapterLineSplitter()
        stdout.fileHandleForReading.readabilityHandler = { handle in
            let data: Data
            switch handle.readReady() {
            case .bytes(let ready): data = ready
            case .retry: return
            case .end:
                handle.readabilityHandler = nil
                try? handle.close()
                batch.close()
                return
            }
            // Decoded here, on the pipe's queue: an artwork line is megabytes of JSON.
            for update in splitter.append(data).compactMap(SystemNowPlayingFeed.Update.decode) {
                batch.submit(update)
            }
        }
        let started = Date()
        let reader = stdout.fileHandleForReading
        stream.terminationHandler = { _ in
            // An orphaned perl that kept stdout would hold this pipe open across every restart.
            ChildOutputEnds.closeAfterExit(reading: [reader])
            batch.close()
            onExit(Date().timeIntervalSince(started))
        }
        return (stream, stdin, stdout)
    }

    func launch(
        _ stream: Process, stdout: Pipe, batch: MainActorLineBatch<SystemNowPlayingFeed.Update>,
        onFailure: @escaping @MainActor @Sendable () -> Void
    ) {
        launcher.launch(stream) { _ in
            stdout.fileHandleForReading.readabilityHandler = nil
            batch.close()
            Task { @MainActor in onFailure() }
        }
    }
}
