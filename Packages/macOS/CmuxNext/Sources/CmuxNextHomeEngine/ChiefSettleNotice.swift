import CmuxNextCompat
import CmuxNextHomeModel
import Foundation

/// The Chief conversation's notice while a turn waits for the compactor to
/// summarize the view: `<chief home>/state/settle.json`, written by the host
/// only while a turn waits (optchat-chief settle_status.rs). After a large
/// import the first settle takes minutes; the notice says how far it is.
/// It also says when a turn's session is slow to start because the machine is
/// loaded (`startingSecs`): the start keeps going, and silence would look like a hang.
///
/// The rule is `chief_brain.settle_notice` in cmux-home-rules; this type turns its answer into
/// the localized text.
nonisolated struct ChiefSettleNotice {
    /// The notice for the file's contents (nil: no file), or the compactor's pause
    /// (`compactorPaused`); nil when it is not a wait.
    static func text(json: Data?, compactorPaused: Bool) -> String? {
        let request = Request(json: json.flatMap { String(data: $0, encoding: .utf8) }, compactorPaused: compactorPaused)
        guard let reply: Reply = try? HomeRules.chiefBrain("settle_notice", request), let notice = reply.notice else {
            return nil
        }
        switch notice.kind {
        case "stillStarting":
            return notice.seconds.map { HomeStrings.chiefStillStarting(seconds: $0) }
        case "organizing":
            guard let built = notice.built, let total = notice.total else { return nil }
            return HomeStrings.chiefOrganizing(built: built, total: total)
        case "memoryPaused":
            return HomeStrings.chiefMemoryPaused
        default:
            return nil
        }
    }

    private nonisolated struct Request: Encodable {
        var json: String?
        var compactorPaused: Bool
    }

    /// `chief_brain::notices::SettleNotice`, flat.
    private nonisolated struct Notice: Decodable {
        var kind: String
        var seconds: Int?
        var built: Int?
        var total: Int?
    }

    private nonisolated struct Reply: Decodable {
        var notice: Notice?
    }
}

/// Watches the Chief home's `state/` folder (the host renames `settle.json` and `compactor.json`
/// into it, or removes it) and reports the notice on every change; nil when
/// no turn waits. Kernel events on the folder, no polling.
public nonisolated final class ChiefSettleWatch: Sendable {
    private struct State {
        var source: (any DispatchSourceFileSystemObject)?
        var cancelled = false
    }

    private let state = Mutex(State())

    /// `report` runs on the main actor with the current notice, once now and
    /// after every change of the folder.
    public init(home: ChiefHome, report: @escaping @MainActor @Sendable (String?) -> Void) {
        let folder = home.settleStatusFile.deletingLastPathComponent()
        let file = home.settleStatusFile
        let queue = DispatchQueue(label: "com.cmuxterm.app.next.chief-settle")
        let send: @Sendable (String?) -> Void = { text in Task { @MainActor in report(text) } }
        queue.async { [weak self] in
            guard let self else { return }
            self.startOnWatchQueue(queue: queue, folder: folder, file: file, send: send)
        }
    }

    private func startOnWatchQueue(queue: DispatchQueue, folder: URL, file: URL, send: @escaping @Sendable (String?) -> Void) {
        guard !state.withLock({ $0.cancelled }) else { return }
        try? FileManager.checked.createDirectory(at: folder, withIntermediateDirectories: true)
        let fd = open(folder.path, O_EVTONLY)
        if fd >= 0 {
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: queue)
            source.setCancelHandler { close(fd) }
            source.setEventHandler { Self.read(file, send) }
            let attached = state.withLock { current -> Bool in
                guard !current.cancelled else { return false }
                current.source = source
                return true
            }
            if attached {
                source.resume()
            } else {
                source.cancel()
                source.resume()
                return
            }
        }
        guard !state.withLock({ $0.cancelled }) else { return }
        Self.read(file, send)
    }

    deinit { cancel() }

    public func cancel() {
        state.withLock { current in
            current.cancelled = true
            current.source?.cancel()
            current.source = nil
        }
    }

    private static func read(_ file: URL, _ send: @Sendable (String?) -> Void) {
        // concurrency-allow: runs on the watch queue (small JSON files), never the main actor.
        let data = try? Data(contentsOf: file)
        // `state/compactor.json`: the compactor cannot build summaries (optchat-chief
        // settle_status.rs `compactor_fault`), a system notice, never a Chief message (cx-oqnw3).
        // concurrency-allow: the same watch queue.
        let paused = FileManager.default.fileExists(atPath: file.deletingLastPathComponent().appendingPathComponent("compactor.json").path)
        send(ChiefSettleNotice.text(json: data, compactorPaused: paused))
    }
}
