import AppKit
import CmuxNextAgentActivity
import CmuxNextAgentPane
@testable import CmuxNextApp
import Foundation
import Testing

    /// A staged begin past the former 1 GiB peer limit is taken, on its own and as a batch's first
    /// file; the stage is an empty file until chunks come, and is cancelled here.
    @Test(arguments: [(1 << 30) + 1, 8 << 30])
    func aStagedPeerBeginOfAnySizeIsTaken(size: Int) async throws {
        try await Self.withPeerStager { stager, session in
            let batches: [[AgentPaneUploadBatchEntry]?] = [nil, [AgentPaneUploadBatchEntry(name: "big.bin", size: size),
                                                                 AgentPaneUploadBatchEntry(name: "next.bin", size: size)]]
            for batch in batches {
                let reply = await stager(.begin(name: "big.bin", size: size, batchToken: nil, batch: batch), session)
                #expect(reply["ok"] as? Bool == true, "\(reply)")
                let token = try #require((reply["value"] as? [String: Any])?["token"] as? String)
                _ = await stager(.cancel(token: token), session)
            }
        }
    }

    /// A batch past the former 1 GiB total, of files each under it, is taken.
    @Test func aStagedPeerBatchPastTheFormerTotalIsTaken() async throws {
        let part = 600 * 1024 * 1024
        try await Self.withPeerStager { stager, session in
            let batch = [AgentPaneUploadBatchEntry(name: "a.mov", size: part), AgentPaneUploadBatchEntry(name: "b.mov", size: part)]
            let reply = await stager(.begin(name: "a.mov", size: part, batchToken: nil, batch: batch), session)
            #expect(reply["ok"] as? Bool == true, "\(reply)")
            let value = try #require(reply["value"] as? [String: Any])
            #expect(value["batchToken"] is String)
            let token = try #require(value["token"] as? String)
            _ = await stager(.cancel(token: token), session)
        }
    }

    /// A cancellation while the peer is reading the staged file cancels the transfer first, then
    /// removes the stage. The host never observes a path whose file was already unlinked.
    @Test func cancellingAStagedPeerFinishWaitsForTransferCleanup() async throws {
        let host = SlowPeerUploadHost()
        try await Self.withPeerStager(host: host) { stager, session in
            let reply = await stager(.begin(name: "slow.bin", size: 1, batchToken: nil, batch: nil), session)
            let token = try #require((reply["value"] as? [String: Any])?["token"] as? String)
            _ = await stager(.chunk(token: token, offset: 0, data: AgentPaneUploadChunk(Data([1]))), session)
            let finishing = Task { @MainActor in _ = await stager(.finish(token: token), session) }
            let staged = await host.waitForFile()
            #expect(FileManager.default.fileExists(atPath: staged.path))
            _ = await stager(.cancel(token: token), session)
            #expect(!FileManager.default.fileExists(atPath: staged.path))
            _ = await finishing.value
        }
    }

    /// The page's begin past the former 1 GiB decoder limit, alone or with a batch naming a file past
    /// it, decodes as the bridge decodes it (``DecodedStagedBegins``) and the peer stager takes it.
    @Test(arguments: [2 << 30, 8 << 30])
    func aDecodedBeginOfAnySizeReachesThePeerStager(size: Int) async throws {
        try await Self.withPeerStager { stager, session in
            for (params, begin) in DecodedStagedBegins.cases(size: size) {
                let stage = try #require(DecodedStagedBegins.decode(params), "the decoder refused \(params)")
                #expect(stage == begin)
                let reply = await stager(stage, session)
                #expect(reply["ok"] as? Bool == true, "\(reply)")
                let token = try #require((reply["value"] as? [String: Any])?["token"] as? String)
                _ = await stager(.cancel(token: token), session)
            }
        }
    }

    private static func code(_ reply: [String: Any]) -> String? {
        (reply["error"] as? [String: Any])?["code"] as? String
    }
}

private actor SlowPeerUploadHost: AgentPaneHostProviding {
    private var startedFile: URL?
    private var waiters: [CheckedContinuation<URL, Never>] = []

    func handshake(sessionId: String?) async throws -> AgentPaneHandshake { .mock }

    func putFile(sessionId: String, name: String, file: URL) async throws -> String {
        startedFile = file
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume(returning: file) }
        try await Task.sleep(for: .seconds(3_600))
        return "/home/peer/\(name)"
    }

    func waitForFile() async -> URL {
        if let startedFile { return startedFile }
        return await withCheckedContinuation { waiters.append($0) }
    }
}
