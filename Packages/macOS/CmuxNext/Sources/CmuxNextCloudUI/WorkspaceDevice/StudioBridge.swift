import CmuxNextCompat
import CmuxNextWakeups
import Darwin
import Foundation

@MainActor
protocol StudioTransport: StudioSink {
    func start(receive: @escaping @MainActor @Sendable (Data) -> Void,
               ended: @escaping @MainActor @Sendable () -> Void)
    func save(_ state: StudioLayout, receipt: String, failed: @escaping @MainActor @Sendable () -> Void)
    func stop()
}

/// One pipe pair for the entire device. The helper owns sign-in, the
/// authenticated transport, remote process lifetimes and preview listeners.
@MainActor
final class StudioBridge: StudioTransport {
    private let input = Pipe()
    private let feed: PipeFeed
    private var stopped = false
    private var reading: Task<Void, Never>?
    private var queued = 0
    private var queuedSaves = 0
    private var failed: (@MainActor () -> Void)?

    init() { feed = PipeFeed(input.fileHandleForWriting) }

    func start(receive: @escaping @MainActor @Sendable (Data) -> Void,
               ended: @escaping @MainActor @Sendable () -> Void) {
        guard reading == nil, !stopped else { return }
        failed = ended
        let source = input.fileHandleForReading
        // task-owner: the bridge closes the input in stop(). The helper
        // then exits, which also ends the bounded readyChunks stream.
        reading = Task.detached(priority: .userInitiated) { [weak self] in
            await Self.run(source, receive: receive)
            await self?.end()
        }
    }

    @concurrent nonisolated private static func run(_ input: FileHandle,
                                        receive: @escaping @MainActor @Sendable (Data) -> Void) async {
        let process = Process()
        let output = Pipe()
        let home = FileManager.default.homeDirectoryForCurrentUser
        let helperCandidates = [
            home.appending(path: ".local/bin/fexe-thin", directoryHint: .notDirectory),
            home.appending(path: ".local/bin/fexe-thin-lark-next", directoryHint: .notDirectory),
        ]
        guard let helper = helperCandidates.first(where: { FileManager.checked.isExecutableFile(atPath: $0.path) }) else {
            await receive(Data("{\"type\":\"offline\",\"state\":\"missing\",\"text\":\"Install fexe-thin to use Cloud.\"}".utf8))
            return
        }
        process.executableURL = helper
        process.arguments = ["studio", "native", "--lark"]
        process.environment = [
            "HOME": home.path,
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "FEXE_THIN_CONFIG": home.appending(path: ".config/fexe-thin", directoryHint: .isDirectory).path
        ]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch {
            try? input.close()
            return
        }
        try? input.close()
        let reader = output.fileHandleForReading
        let (chunks, stopReading) = reader.readyChunks()
        defer {
            stopReading()
            try? reader.close()
        }
        var packets = DevicePackets()
        for await chunk in chunks {
            guard !Task.isCancelled else { return }
            do {
                for message in try packets.append(chunk) { await receive(message) }
            } catch { return }
        }
    }

    /// Encoding and writing use the same serial PipeFeed as input. Never
    /// overtake a layout save when sending a new conversation's first turn.
    func save(_ state: StudioLayout, receipt: String, failed: @escaping @MainActor @Sendable () -> Void) {
        guard !stopped, queuedSaves < 3 else { return failed() }
        queuedSaves += 1
        feed.write { [weak self] descriptor in
            do {
                let snapshot = try JSONEncoder().encode(state)
                guard snapshot.count <= 32 << 20 else { throw CocoaError(.fileWriteOutOfSpace) }
                let message = ["op": "save", "request": receipt, "text": String(decoding: snapshot, as: UTF8.self)]
                let data = try JSONEncoder().encode(message)
                let success = Self.write(data, to: descriptor)
                MainDelivery().run { [weak self] in
                    self?.queuedSaves -= 1
                    if !success { failed(); self?.end() }
                }
            } catch {
                MainDelivery().run { [weak self] in self?.queuedSaves -= 1; failed() }
            }
        }
    }

    @discardableResult
    func send(_ value: StudioMessage) -> Bool {
        guard !stopped, let data = try? JSONSerialization.data(withJSONObject: value) else { return false }
        guard data.count <= (8 << 20) - queued else {
            end()
            return false
        }
        queued += data.count
        feed.write { [weak self] descriptor in
            let success = Self.write(data, to: descriptor)
            MainDelivery().run { [weak self] in
                self?.queued -= data.count
                if !success { self?.end() }
            }
        }
        return true
    }

    nonisolated private static func write(_ packet: Data, to descriptor: Int32) -> Bool {
        var line = packet
        line.append(10)
        return line.withUnsafeBytes { bytes -> Bool in
            guard let start = bytes.baseAddress else { return false }
            var sent = 0
            while sent < bytes.count {
                let n = blockingWrite(descriptor, start.advanced(by: sent), bytes.count - sent)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { return false }
                sent += n
            }
            return true
        }
    }

    private func end() {
        guard !stopped else { return }
        let completion = failed
        stop()
        completion?()
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        failed = nil
        feed.close()
        reading = nil
    }
}

/// A pipe read can split UTF-8 or contain the end of one line and several
/// complete ones. The receive limit includes escaping of a saved layout.
nonisolated struct DevicePackets {
    private var pending = Data()
    let limit: Int

    init(limit: Int = 72 << 20) { self.limit = limit }

    mutating func append(_ chunk: Data) throws -> [Data] {
        var lines: [Data] = []
        var position = chunk.startIndex
        while position < chunk.endIndex {
            let boundary = chunk[position...].firstIndex(of: 10) ?? chunk.endIndex
            guard boundary - position <= limit - pending.count else { throw CocoaError(.fileReadTooLarge) }
            pending.append(contentsOf: chunk[position..<boundary])
            guard boundary < chunk.endIndex else { break }
            if !pending.isEmpty { lines.append(pending); pending = Data() }
            position = boundary + 1
        }
        return lines
    }
}
