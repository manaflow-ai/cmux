// DEBUG and Demo builds only: never compiled into Production.
#if os(iOS) && DEBUG
import CmuxMobileArtifacts
import CmuxMobileTransport
import CryptoKit
import Foundation
import os

private let log = Logger(subsystem: "dev.cmux.mobile", category: "files-probe")

/// DEBUG only: the files leg of `cmux_next_pair_e2e.py` (scripts/ci). Launched with
/// `-CmuxMobileFilesProbe <Mac folder> [-CmuxMobileFilesProbeMac <Mac name>]
/// [-CmuxMobileFilesProbeUpload <file on this iPhone>]`, it runs the app's own file code over the
/// paired link and writes each step to `Documents/files-probe.json` as it ends:
///
/// - the folder's listing (`folders` `list`);
/// - previews of `notes.txt`, `pic.png` and `doc.pdf` through `LinkFileArtifactSource`, each
///   with the file bytes that crossed the link, its seconds and its SHA-256;
/// - `notes.txt` opened again (a kept copy: no file bytes), then, once the rig has rewritten it
///   on the Mac and written `Documents/files-probe-changed`, twice more (read again, then kept);
/// - a small upload, and the upload file with the link closed twice mid-way (`LinkUpload.Resume`);
/// - the sign-out hook (`ArtifactThumbnailCacheLifecycle.clearForSignOut`), then `notes.txt`
///   once more (read again: nothing kept).
@MainActor
enum FilesProbe {
    private static var started = false
    private static var current: (any MacLink)?

    static func start(on link: any MacLink, macName: String) {
        let defaults = UserDefaults.standard
        guard let folder = defaults.string(forKey: "CmuxMobileFilesProbe"),
              defaults.string(forKey: "CmuxMobileFilesProbeMac").map({ $0 == macName }) ?? true else { return }
        current = link
        guard !started else { return }
        started = true
        let upload = defaults.string(forKey: "CmuxMobileFilesProbeUpload")
        Task.detached(priority: .userInitiated) { await run(folder: folder, macName: macName, upload: upload) }
    }

    /// The Mac's served link now.
    private static func link() -> (any MacLink)? { current }

    /// The served link that replaced `old` (the probe closed it), within two minutes.
    nonisolated private static func link(after old: any MacLink) async -> (any MacLink)? {
        for _ in 0..<600 {
            if let now = await link(), now !== old { return now }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return nil
    }

    /// Counts the file bytes a preview read from the Mac (every frame after a channel's header).
    final class CountingLink: MacLink, @unchecked Sendable {
        let base: any MacLink
        let bytes = OSAllocatedUnfairLock(initialState: 0)
        init(_ base: any MacLink) { self.base = base }
        var transport: TransportKind { base.transport }
        var states: AsyncStream<LinkState> { base.states }
        var peerScope: String { base.peerScope }
        func openChannel(service: String, args: [String: String]) async throws -> any LinkChannel {
            CountingChannel(try await base.openChannel(service: service, args: args), bytes: bytes)
        }
        func ping() async throws -> UInt32 { try await base.ping() }
        func close() async { await base.close() }
    }

    final class CountingChannel: LinkChannel, @unchecked Sendable {
        let base: any LinkChannel
        let bytes: OSAllocatedUnfairLock<Int>
        private let first = OSAllocatedUnfairLock(initialState: true)
        init(_ base: any LinkChannel, bytes: OSAllocatedUnfairLock<Int>) { (self.base, self.bytes) = (base, bytes) }
        var id: UInt32 { base.id }
        var closedBy: LinkError? { base.closedBy }
        func send(_ data: Data) async throws { try await base.send(data) }
        func receive() async throws -> Data? {
            let data = try await base.receive()
            let header = first.withLock { isFirst -> Bool in defer { isFirst = false }; return isFirst }
            if let data, !header { bytes.withLock { $0 += data.count } }
            return data
        }
        func close(code: String, reason: String) async { await base.close(code: code, reason: reason) }
    }

    nonisolated private static func hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    nonisolated private static func seconds(since start: ContinuousClock.Instant) -> Double {
        let took = (ContinuousClock.now - start).components
        return Double(took.seconds) + Double(took.attoseconds) / 1e18
    }

    nonisolated private static func write(_ steps: [[String: Any]], phase: String) {
        guard let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first,
              let data = try? JSONSerialization.data(withJSONObject: ["phase": phase, "steps": steps]) else { return }
        try? FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        try? data.write(to: documents.appendingPathComponent("files-probe.json"), options: .atomic)
        log.info("files probe: \(phase, privacy: .public), \(steps.count) steps")
    }

    /// One preview through the app's own source: what it showed, and what it cost.
    nonisolated private static func open(_ name: String, kind: TerminalArtifact.Kind, step: String, folder: String,
                                         macName: String) async -> [String: Any] {
        var result: [String: Any] = ["step": step, "name": name]
        guard let base = await link() else { return result.merging(["error": "no link"]) { $1 } }
        let counting = CountingLink(base)
        let source = LinkFileArtifactSource(macName: macName, baseDirectory: folder,
                                            thumbnailCacheScope: "files-probe/\(macName)") { counting }
        let start = ContinuousClock.now
        do {
            switch try await source.load(TerminalArtifact(reference: name, kind: kind)) {
            case .text(let text): result.merge(["shown": "text", "size": text.utf8.count, "sha256": hex(Data(text.utf8))]) { $1 }
            case .image(let data): result.merge(["shown": "image", "size": data.count, "sha256": hex(data)]) { $1 }
            case .pdf(let data): result.merge(["shown": "pdf", "size": data.count, "sha256": hex(data)]) { $1 }
            default: result["shown"] = "other"
            }
        } catch {
            result["error"] = String(describing: error)
        }
        result["seconds"] = seconds(since: start)
        result["linkBytes"] = counting.bytes.withLock { $0 }
        return result
    }

    nonisolated private static func list(_ folder: String) async -> [String: Any] {
        var result: [String: Any] = ["step": "list"]
        let start = ContinuousClock.now
        do {
            guard let link = await link() else { throw LinkError(code: "offline", message: "no link") }
            let channel = try await link.openChannel(service: "folders", args: ["op": "list", "path": folder, "hidden": "0"])
            var bytes = Data()
            while let chunk = try await channel.receive() { bytes.append(chunk) }
            let listing = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any]
            let names = (listing?["entries"] as? [[String: Any]])?.compactMap { $0["name"] as? String } ?? []
            result.merge(["entries": names.count, "names": names.sorted().prefix(8).map { $0 }, "bytes": bytes.count,
                          "closed": channel.closedBy?.code ?? ""]) { $1 }
        } catch {
            result["error"] = String(describing: error)
        }
        result["seconds"] = seconds(since: start)
        return result
    }

    /// An upload with `LinkUpload.Resume`; with `cuts`, the probe closes the link when the upload
    /// passes each fraction, and the next served link goes on.
    nonisolated private static func upload(_ payload: LinkUpload.Payload, name: String, step: String, folder: String,
                                           cuts: [Double]) async -> [String: Any] {
        var result: [String: Any] = ["step": step, "name": name]
        guard let first = await link() else { return result.merging(["error": "no link"]) { $1 } }
        struct State: @unchecked Sendable { var link: any MacLink; var cuts: [Double]; var closing = false; var reports: [Int] = []; var resumedAt: [Int] = []; var fresh = true }
        let state = OSAllocatedUnfairLock(initialState: State(link: first, cuts: cuts))
        var resume = LinkUpload.Resume(relink: {
            let old = state.withLock { $0.link }
            guard let next = await link(after: old) else { return nil }
            state.withLock { $0.link = next; $0.closing = false; $0.fresh = true }
            return next
        }, progress: { sent, size in
            let cut = state.withLock { state -> (any MacLink)? in
                // The first report of a try is what the Mac holds.
                if state.fresh { state.fresh = false; state.resumedAt.append(sent) }
                state.reports.append(sent)
                guard !state.closing, let next = state.cuts.first, Double(sent) >= next * Double(size), sent < size else { return nil }
                state.cuts.removeFirst()
                state.closing = true
                return state.link
            }
            if let cut { Task.detached { await cut.close() } }
        })
        resume.minimumBytes = 0
        let start = ContinuousClock.now
        do {
            result["path"] = try await LinkUpload.upload(payload, name: name, cwd: folder, over: first, resume: resume)
        } catch let failure as LinkUpload.Failure {
            result.merge(["error": failure.code, "message": failure.message]) { $1 }
        } catch {
            result["error"] = String(describing: error)
        }
        result["seconds"] = seconds(since: start)
        let (resumedAt, reports, left) = state.withLock { ($0.resumedAt, $0.reports, $0.cuts.count) }
        result.merge(["resumedAt": resumedAt, "cutsLeft": left, "reports": reports.count,
                      "forward": zip(reports, reports.dropFirst()).filter { $0 > $1 }.count]) { $1 }
        return result
    }

    nonisolated private static func run(folder: String, macName: String, upload file: String?) async {
        var steps: [[String: Any]] = []
        func add(_ step: [String: Any], phase: String = "running") { steps.append(step); write(steps, phase: phase) }
        add(await list(folder))
        add(await open("pic.png", kind: .image, step: "image", folder: folder, macName: macName))
        add(await open("doc.pdf", kind: .pdf, step: "pdf", folder: folder, macName: macName))
        add(await open("notes.txt", kind: .text, step: "open-1", folder: folder, macName: macName))
        add(await open("notes.txt", kind: .text, step: "open-2", folder: folder, macName: macName), phase: "change-it")
        // The rig rewrites notes.txt on the Mac (same size, other bytes), then leaves its mark.
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        let mark = documents?.appendingPathComponent("files-probe-changed").path ?? ""
        for _ in 0..<600 where !FileManager.default.fileExists(atPath: mark) { try? await Task.sleep(for: .milliseconds(200)) }
        add(await open("notes.txt", kind: .text, step: "open-3-changed", folder: folder, macName: macName))
        add(await open("notes.txt", kind: .text, step: "open-4", folder: folder, macName: macName))
        add(await upload(.data(Data("a small note from the phone\n".utf8)), name: "small.txt", step: "upload-small", folder: folder, cuts: []))
        if let file {
            add(await upload(.file(URL(fileURLWithPath: file)), name: "big.bin", step: "upload-cut", folder: folder, cuts: [0.3, 0.7]))
        }
        ArtifactThumbnailCacheLifecycle.clearForSignOut()
        add(await open("notes.txt", kind: .text, step: "open-after-clear", folder: folder, macName: macName), phase: "done")
    }
}
#endif
