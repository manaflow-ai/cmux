import Foundation

private protocol TailDisk {
    func url(for id: String) -> URL
    func write(_ tail: JSONValue?, for id: String)
    func read(_ id: String) async -> JSONValue?
}

extension BeforeTailDisk: TailDisk {}
extension AfterTailDisk: TailDisk {}

@main private struct ChatCacheSaveBurst {
    private static let fileCount = 500
    private static let batchSize = 16
    private static let pairs = 9

    private static func tail(_ characters: Int) -> JSONValue {
        .object(["events": .array([.object(["text": .string(String(repeating: "x", count: characters))])])])
    }

    private static func populate(_ disk: some TailDisk) throws {
        let data = Data(tail(4_096).compactText.utf8)
        for index in 0..<fileCount {
            let url = disk.url(for: "tail-\(index)")
            try data.write(to: url)
            let modified = Date(timeIntervalSince1970: 1_000 + Double(index))
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        }
    }

    private static func sample(_ disk: some TailDisk, tail: JSONValue) async -> Double {
        for index in 0..<batchSize { disk.write(tail, for: "tail-\(index)") }
        let start = ContinuousClock.now
        let opened = await disk.read("tail-0")
        let duration = start.duration(to: .now).components
        precondition(opened == tail, "The selected read did not see its latest save")
        return Double(duration.seconds) * 1_000 + Double(duration.attoseconds) / 1e15
    }

    static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let before = BeforeTailDisk(directory: root.appending(path: "before"))
        let after = AfterTailDisk(directory: root.appending(path: "after"))
        for folder in [before.directory, after.directory] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try populate(before)
        try populate(after)

        var beforeSamples: [Double] = []
        var afterSamples: [Double] = []
        for trial in 0..<pairs {
            let changed = tail(trial.isMultiple(of: 2) ? 4_160 : 4_096)
            if trial.isMultiple(of: 2) {
                beforeSamples.append(await sample(before, tail: changed))
                afterSamples.append(await sample(after, tail: changed))
            } else {
                afterSamples.append(await sample(after, tail: changed))
                beforeSamples.append(await sample(before, tail: changed))
            }
            print(String(format: "CHAT_CACHE_SAVE_BURST pair=%d base_ms=%.3f head_ms=%.3f",
                         trial + 1, beforeSamples[trial], afterSamples[trial]))
        }
        let beforeMedian = beforeSamples.sorted()[pairs / 2]
        let afterMedian = afterSamples.sorted()[pairs / 2]
        print(String(format: "CHAT_CACHE_SAVE_BURST base_p50_ms=%.3f head_p50_ms=%.3f", beforeMedian, afterMedian))
    }
}
