#if os(iOS) && DEBUG
import Foundation
import UIKit

/// Pressure by hand on a phone (`CMUX_MOBILE_CHIEF_BENCH=...,pressure=N`, verify/chief-bench.md):
/// what the phone's own display and main thread did while a person used the conversation,
/// written where it can be read afterwards.
///
/// The bench's numbers come from a simulator, which has a Mac's processor and a 60 Hz display:
/// it cannot say whether a phone dropped a frame. Under pressure the recorder the bench uses
/// (``ChiefBenchRecorder``) runs here in ten-second stretches, and each stretch is appended as
/// one JSON line (a ``ChiefBenchPhase`` and the time) to `Library/Caches/chief-pressure.jsonl`
/// in the app's container. With `log=2` a stretch whose main thread ran late also leaves its
/// call stacks in `chief-pressure-stacks.txt` (the newest such stretch; folded, as
/// `chief-bench.py --stacks` reads them).
///
/// Nothing is drawn, and nothing leaves the phone: the file is read by whoever copies it out of
/// the app's container. It starts over at each launch and when it passes 2 MB.
@MainActor
public final class ChiefBenchPressureLog {
    public static let shared = ChiefBenchPressureLog()
    public static let fileName = "chief-pressure.jsonl"
    public static let stacksFileName = "chief-pressure-stacks.txt"
    static let stretchSeconds = 10
    static let sizeLimit = 2_000_000

    private let recorder = ChiefBenchRecorder()
    private var task: Task<Void, Never>?

    public static var folder: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
    }

    private struct Line: Encodable {
        var at: String
        var index: Int
        var active: Bool
        var device: String
        var system: String
        var maxFPS: Int
        var phase: ChiefBenchPhase
    }

    /// Starts recording (once a launch). Not while the bench's runner drives the app: it has
    /// its own recorder, and a transcript reports its updates to one.
    public func start(stacks: Bool) {
        guard task == nil, ProcessInfo.processInfo.environment[ChiefBenchRunner.channelKey] == nil else { return }
        let file = Self.folder.appendingPathComponent(Self.fileName)
        let stacksFile = Self.folder.appendingPathComponent(Self.stacksFileName)
        try? FileManager.default.removeItem(at: file)
        try? FileManager.default.removeItem(at: stacksFile)
        recorder.kept = { ChiefSession.transcripts.heldMessageCount }
        task = Task { [recorder] in
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let stamp = ISO8601DateFormatter()
            var index = 0
            while !Task.isCancelled {
                recorder.begin("pressure", still: false, traced: false, sampling: stacks)
                try? await Task.sleep(for: .seconds(Self.stretchSeconds))
                let active = UIApplication.shared.applicationState == .active
                guard let phase = recorder.end() else { continue }
                let screen = ChiefDemoHook.shared.controller?.viewIfLoaded?.window?.screen
                let line = Line(at: stamp.string(from: Date()), index: index, active: active, device: Self.model,
                                system: UIDevice.current.systemVersion, maxFPS: screen?.maximumFramesPerSecond ?? 0, phase: phase)
                index += 1
                guard let data = try? encoder.encode(line) else { continue }
                Self.append(data + Data([0x0A]), to: file)
                if stacks, phase.cpuLate60Ms > 0, !recorder.stacks.isEmpty {
                    try? recorder.stacks.write(to: stacksFile, atomically: true, encoding: .utf8)
                }
            }
        }
    }

    private static func append(_ data: Data, to file: URL) {
        let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int) ?? 0
        if size > sizeLimit { try? FileManager.default.removeItem(at: file) }
        if let handle = try? FileHandle(forWritingTo: file) {
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
            try? handle.close()
        } else {
            try? data.write(to: file, options: .atomic)
        }
    }

    /// The hardware identifier (`iPhone17,4`).
    private static var model: String {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }
}
#endif
