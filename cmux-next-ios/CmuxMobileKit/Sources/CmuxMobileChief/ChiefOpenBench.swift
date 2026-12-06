#if DEBUG
import CmuxMobileTransport
import Foundation
#if canImport(Network)
import Network
#endif

/// DEBUG: the time from a fresh `chief` channel to Chief's first page (the store's 50 messages), over the
/// phone's real link to its Mac, for each way the phone has opened Chief:
///
/// - `five`: before #75037. The coordinator's `conversation-list`, the backend's own, `subscribe`, a tail-1
///   snapshot, then the store's tail 50. 5 round trips.
/// - `three`: #75037. One `conversation-list`, then `subscribe` and the tail-1 snapshot in one write, then
///   the store's tail 50. 3 round trips.
/// - `two`: the follow-up. One `conversation-list`, then `subscribe` and the tail-100 snapshot in one
///   write, which is the first page. 2 round trips.
///
/// The clock stops when the first page's reply lands. The history sync's own tail-100 read is the same in
/// all three and is answered after the first page on the ordered channel, so the bench does not send it.
///
/// A launch whose environment has `CMUX_MOBILE_CHIEF_OPEN_BENCH=N` runs N rounds once Chief is live and
/// writes the report to ``relativePath`` in the app's data container (`scripts/chief-open-bench.sh` reads
/// it with devicectl; `CMUX_MOBILE_CHIEF_OPEN_BENCH_NONCE` comes back in the report, so the script knows
/// the report is this launch's whatever the phone's clock says). Each round runs the three in turn, each on
/// its own channel, closed before the next opens, rotating which goes first, so a slow moment of the
/// network does not fall on one of them only.
public enum ChiefOpenBench {
    public static let environmentKey = "CMUX_MOBILE_CHIEF_OPEN_BENCH"
    public static let nonceKey = "CMUX_MOBILE_CHIEF_OPEN_BENCH_NONCE"
    public static let relativePath = "Library/Application Support/cmux-dogfood/chief-open-bench.json"

    public enum Opening: String, CaseIterable, Codable, Sendable { case five, three, two }

    public struct Timing: Codable, Sendable, Equatable {
        public var p50Ms: Double
        public var p95Ms: Double
        public var runs: Int
        public var samplesMs: [Double]
    }

    public struct Report: Codable, Sendable {
        /// The launch's `CMUX_MOBILE_CHIEF_OPEN_BENCH_NONCE`.
        public var nonce: String?
        public var startedAt: Date
        public var finishedAt: Date
        /// The interfaces the phone's default route used while it ran (`cellular`, `wifi`, ...).
        public var interfaces: [String]
        /// The link's transport (`wireguard`, `webrtc`).
        public var transport: String
        public var messagesInChat: Int
        public var timings: [String: Timing]
        public var error: String?
    }

    private static let started = BenchFlag()

    /// Starts the bench once per launch when the environment asks for it.
    public static func startIfAsked(link: any MacLink, environment: [String: String] = ProcessInfo.processInfo.environment) {
        guard let value = environment[environmentKey], let runs = Int(value), runs > 0 else { return }
        guard started.set() else { return }
        let nonce = environment[nonceKey]
        Task.detached(priority: .userInitiated) {
            var report = await run(link: link, runs: min(runs, 200))
            report.nonce = nonce
            write(report)
        }
    }

    /// Runs `runs` rounds and reports each sequence's p50 and p95; an error ends it early and is reported.
    public static func run(link: any MacLink, runs: Int) async -> Report {
        let startedAt = Date()
        let interfaces = await currentInterfaces()
        var samples: [Opening: [Double]] = [:]
        var messages = 0
        var failure: String?
        let order = Opening.allCases
        rounds: for round in 0..<runs {
            let shift = round % order.count
            for sequence in order[shift...] + order[..<shift] {
                do {
                    let (ms, count) = try await time(sequence, link: link)
                    samples[sequence, default: []].append(ms)
                    messages = max(messages, count)
                } catch {
                    failure = "\(sequence.rawValue): \(error)"
                    break rounds
                }
            }
        }
        var timings: [String: Timing] = [:]
        for (sequence, values) in samples {
            timings[sequence.rawValue] = Timing(p50Ms: percentile(values, 0.5), p95Ms: percentile(values, 0.95),
                                                runs: values.count, samplesMs: values)
        }
        return Report(nonce: nil, startedAt: startedAt, finishedAt: Date(), interfaces: interfaces, transport: "\(link.transport)",
                      messagesInChat: messages, timings: timings, error: failure)
    }

    /// One open on a fresh channel: milliseconds to the first page, and the chat's newest seq. The channel
    /// is closed before this returns, so opens never pile up on the link.
    static func time(_ sequence: Opening, link: any MacLink) async throws -> (Double, Int) {
        let channel = try await link.openChannel(service: ChiefDaemonBackend.service, args: DaemonClient.compressedLineArgs)
        let client = DaemonClient(channel: channel, compressedLines: true)
        do {
            let result = try await time(sequence, client: client)
            await client.close()
            return result
        } catch {
            await client.close()
            throw error
        }
    }

    private static func time(_ sequence: Opening, client: DaemonClient) async throws -> (Double, Int) {
        let clock = ContinuousClock()
        let start = clock.now
        let list = try data(try await client.request("conversation-list"))
        guard let id = ChiefDaemonBackend.chiefConversation(in: list["conversations"] as? [[String: Any]] ?? []) else {
            throw ConversationBenchError("Chief is not started on this Mac")
        }
        let storePage: [String: Any] = ["conversation": id, "tail": 50]
        let page: [String: Any]
        switch sequence {
        case .five:
            _ = try data(try await client.request("conversation-list"))
            _ = try data(try await client.request("subscribe"))
            _ = try data(try await client.request("conversation-snapshot", params: ["conversation": id, "tail": 1]))
            page = try data(try await client.request("conversation-snapshot", params: storePage))
        case .three:
            let replies = await client.requests([("subscribe", [:]), ("conversation-snapshot", ["conversation": id, "tail": 1])])
            for reply in replies { _ = try data(try reply.get()) }
            page = try data(try await client.request("conversation-snapshot", params: storePage))
        case .two:
            let replies = await client.requests([("subscribe", [:]), ("conversation-snapshot", ["conversation": id, "tail": 100])])
            _ = try data(try replies[0].get())
            page = try data(try replies[1].get())
        }
        let elapsed = clock.now - start
        let ms = Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15
        let count = ((page["conversation"] as? [String: Any])?["last_seq"] as? NSNumber)?.intValue ?? 0
        return (ms, count)
    }

    private static func data(_ line: Data) throws -> [String: Any] {
        guard let reply = try JSONSerialization.jsonObject(with: line) as? [String: Any] else {
            throw ConversationBenchError("bad reply")
        }
        guard reply["ok"] as? Bool != false else { throw ConversationBenchError("\(reply["error"] ?? "refused")") }
        return reply["data"] as? [String: Any] ?? [:]
    }

    static func percentile(_ values: [Double], _ q: Double) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let index = min(sorted.count - 1, Int((q * Double(sorted.count - 1)).rounded()))
        return (sorted[index] * 10).rounded() / 10
    }

    private static func currentInterfaces() async -> [String] {
        #if canImport(Network)
        await withCheckedContinuation { continuation in
            let monitor = NWPathMonitor()
            let once = BenchFlag()
            monitor.pathUpdateHandler = { path in
                guard once.set() else { return }
                monitor.cancel()
                let kinds: [(NWInterface.InterfaceType, String)] = [(.cellular, "cellular"), (.wifi, "wifi"),
                                                                    (.wiredEthernet, "wired"), (.other, "other")]
                continuation.resume(returning: kinds.filter { path.usesInterfaceType($0.0) }.map(\.1))
            }
            monitor.start(queue: DispatchQueue(label: "chief-open-bench.path"))
        }
        #else
        []
        #endif
    }

    private static func write(_ report: Report) {
        let url = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent(relativePath)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(report) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}

struct ConversationBenchError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// A flag set once (the bench's once-per-launch and once-per-path guards).
final class BenchFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var isSet = false
    /// Sets it; true only for the first caller.
    func set() -> Bool {
        lock.withLock {
            defer { isSet = true }
            return !isSet
        }
    }
}
#endif
