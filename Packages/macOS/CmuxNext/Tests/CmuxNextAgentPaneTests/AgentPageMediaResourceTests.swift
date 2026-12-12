@testable import CmuxNextAgentPane
@testable import CmuxNextPages
import Foundation
import Testing

/// A sent video plays in place on the shared page host (`cmux-page://cmux.agent`, #34726): the page's
/// CSP lets it play media from its own origin, and the page host serves a granted file at
/// `__media/<token>` in byte ranges, as the pane's own host does at `cmux-agent://pane/__media/`.
@MainActor
struct AgentPageMediaResourceTests {
    private static func clip(_ bytes: Int) throws -> (folder: URL, file: URL, data: Data) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("agent-page-media-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("clip.mov")
        let data = Data((0 ..< bytes).map { UInt8($0 % 251) })
        try data.write(to: file)
        return (folder, file, data)
    }

    /// Blocks the calling thread (the main actor, in these tests) until `done` signals: a
    /// synchronous wait an async test body may not make itself.
    private nonisolated static func blockingWait(_ done: DispatchSemaphore, seconds: Double) -> Bool {
        done.wait(timeout: .now() + seconds) == .success
    }

    private static func handler(root: URL) -> PageSchemeHandler {
        let handler = PageSchemeHandler(page: .agent, root: root, dynamicSource: AgentPageMediaResource.shared, devServer: nil)
        handler.liveOverride = { WebDevOverride() }
        return handler
    }

    @Test func theAgentPagePlaysMediaFromItsOwnOrigin() {
        let header = PageDescriptor.agent.csp.header
        #expect(header.contains("media-src 'self'"), "\(header)")
        #expect(PageDescriptor.agent.dynamicPrefixes.contains("__media"))
    }

    @Test func aGrantedVideoStreamsInRangesFromThePageHost() async throws {
        let (folder, file, data) = try Self.clip(100)
        defer { try? FileManager.default.removeItem(at: folder) }
        let own = AgentPaneMediaGrants.shared.grant(file)
        #expect(own.hasPrefix("cmux-agent://pane/__media/"))
        // The pane's own host keeps its URL; the page host gets the same token on its origin.
        #expect(AgentPaneMediaGrants.src(own, on: AgentPaneSource.bundledOrigin) == own)
        let src = AgentPaneMediaGrants.src(own, on: AgentPaneMediaGrants.pageOrigin)
        #expect(src.hasPrefix("cmux-page://cmux.agent/__media/") && src.hasSuffix(".mov"), "\(src)")
        let url = try #require(URL(string: src))
        #expect(AgentPaneMediaGrants.shared.file(for: url) == file)

        let handler = Self.handler(root: folder)
        let ranged = try #require(await handler.reply(to: url, range: "bytes=10-19"))
        #expect(ranged.response.statusCode == 206)
        #expect(ranged.response.value(forHTTPHeaderField: "Content-Range") == "bytes 10-19/100")
        #expect(ranged.response.value(forHTTPHeaderField: "Accept-Ranges") == "bytes")
        #expect(ranged.response.value(forHTTPHeaderField: "Content-Type") == "video/quicktime")
        #expect(ranged.body == data.subdata(in: 10 ..< 20))

        let open = try #require(await handler.reply(to: url, range: "bytes=90-"))
        #expect(open.response.statusCode == 206)
        #expect(open.response.value(forHTTPHeaderField: "Content-Range") == "bytes 90-99/100")
        #expect(open.body == data.subdata(in: 90 ..< 100))

        let whole = try #require(await handler.reply(to: url))
        #expect(whole.response.statusCode == 200)
        #expect(whole.body == data)

        let past = try #require(await handler.reply(to: url, range: "bytes=200-"))
        #expect(past.response.statusCode == 416)
        #expect(past.response.value(forHTTPHeaderField: "Content-Range") == "bytes */100")
    }

    @Test func aTokenTheHostNeverGrantedIsNotFound() async throws {
        let (folder, _, _) = try Self.clip(10)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = try #require(URL(string: "cmux-page://cmux.agent/__media/00000000000000000000000000000000.mov"))
        let reply = try #require(await Self.handler(root: folder).reply(to: url, range: "bytes=0-"))
        #expect(reply.response.statusCode == 404)
        #expect(reply.body.isEmpty)
        // A whole-body request (no ranged source path) is never answered with the file.
        let request = try #require(PageSchemeHandler.dynamicRequest(for: url, page: .agent))
        #expect(await PageSchemeHandler.dynamicResponse(to: request, source: AgentPageMediaResource.shared).status == 404)
    }

    @Test func theChromiumChatGetsTheSameRangesWithOnlyTheRangeHeaders() async throws {
        // Chromium asks with the request's Range header and adds the page's own headers itself, so
        // the answer carries the bytes, the type and only Content-Range and Accept-Ranges.
        let (folder, file, data) = try Self.clip(100)
        defer { try? FileManager.default.removeItem(at: folder) }
        let src = AgentPaneMediaGrants.src(AgentPaneMediaGrants.shared.grant(file), on: AgentPaneMediaGrants.pageOrigin)
        let srcURL = try #require(URL(string: src))
        let request = try #require(PageSchemeHandler.dynamicRequest(for: srcURL, page: .agent))
        let ranged = await PageSchemeHandler.rangedResponse(to: request, range: "bytes=10-19", source: AgentPageMediaResource.shared)
        #expect(ranged.status == 206)
        #expect(ranged.mimeType == "video/quicktime")
        #expect(ranged.body == data.subdata(in: 10 ..< 20))
        #expect(ranged.rangeHeaders == ["Content-Range": "bytes 10-19/100", "Accept-Ranges": "bytes"])
        let past = await PageSchemeHandler.rangedResponse(to: request, range: "bytes=500-", source: AgentPageMediaResource.shared)
        #expect(past.status == 416 && past.rangeHeaders["Content-Range"] == "bytes */100")
        let unknownURL = try #require(URL(string: "cmux-page://cmux.agent/__media/ffffffffffffffffffffffffffffffff.mov"))
        let unknown = try #require(PageSchemeHandler.dynamicRequest(for: unknownURL, page: .agent))
        #expect(await PageSchemeHandler.rangedResponse(to: unknown, range: "bytes=0-", source: AgentPageMediaResource.shared).status == 404)
    }

    /// A video's ranges are read and answered off the main actor (each range used to wait on
    /// main-thread turns, and a busy main thread held a local video's first frame for seconds):
    /// the read finishes while the main thread is blocked, in ranges, never the whole file.
    @Test func aGrantedVideoIsReadOffTheMainActorInRanges() async throws {
        let (folder, file, data) = try Self.clip(100)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = try #require(URL(string: AgentPaneMediaGrants.src(AgentPaneMediaGrants.shared.grant(file), on: AgentPaneMediaGrants.pageOrigin)))
        let request = try #require(PageSchemeHandler.dynamicRequest(for: url, page: .agent))
        let read = try #require(PageSchemeHandler.detachedResponse(to: request, range: "bytes=10-19", source: AgentPageResources(session: { nil }, allowed: { false })))
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var answer: PageChromiumResponse?
        Task.detached { answer = await read(); done.signal() }
        // The main actor stays blocked here: a read that needed it never finishes.
        #expect(Self.blockingWait(done, seconds: 10), "the range waited on the main actor")
        #expect(answer?.status == 206)
        #expect(answer?.body == data.subdata(in: 10 ..< 20))
        #expect(answer?.rangeHeaders["Content-Range"] == "bytes 10-19/100")

        // An open range of a big file answers one chunk, never the whole file read first.
        let big = folder.appendingPathComponent("big.mov")
        #expect(FileManager.default.createFile(atPath: big.path, contents: nil))
        let handle = try FileHandle(forWritingTo: big)
        try handle.truncate(atOffset: UInt64(AgentPaneSchemeHandler.mediaChunk * 3))
        try handle.close()
        let bigURL = try #require(URL(string: AgentPaneMediaGrants.src(AgentPaneMediaGrants.shared.grant(big), on: AgentPaneMediaGrants.pageOrigin)))
        let bigRequest = try #require(PageSchemeHandler.dynamicRequest(for: bigURL, page: .agent))
        let open = try #require(PageSchemeHandler.detachedResponse(to: bigRequest, range: "bytes=0-", source: AgentPageResources(session: { nil }, allowed: { false })))
        let first = await open()
        #expect(first.status == 206)
        #expect(first.body.count == AgentPaneSchemeHandler.mediaChunk)
        #expect(first.rangeHeaders["Content-Range"] == "bytes 0-\(AgentPaneSchemeHandler.mediaChunk - 1)/\(AgentPaneSchemeHandler.mediaChunk * 3)")
    }

    /// An attached video's URL is handed out while its reference check runs: its ranges wait on
    /// the check, and a failed check revokes the grant, so nothing of it is ever served.
    @Test func aCheckedGrantServesOnlyAfterItsCheckPasses() async throws {
        let (folder, file, data) = try Self.clip(100)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (gate, open) = AsyncStream.makeStream(of: Bool.self)
        let check = Task { for await passed in gate { return passed }; return false }
        let url = try #require(URL(string: AgentPaneMediaGrants.src(AgentPaneMediaGrants.shared.grant(file, until: check), on: AgentPaneMediaGrants.pageOrigin)))
        let request = try #require(PageSchemeHandler.dynamicRequest(for: url, page: .agent))
        let read = try #require(PageSchemeHandler.detachedResponse(to: request, range: "bytes=0-9", source: AgentPageResources(session: { nil }, allowed: { false })))
        let waiting = Task.detached { await read() }
        open.yield(true)
        let answer = await waiting.value
        #expect(answer.status == 206 && answer.body == data.subdata(in: 0 ..< 10))
        AgentPaneMediaGrants.shared.settle(file, passed: true)
        #expect(AgentPaneMediaGrants.shared.check(for: url) == nil && AgentPaneMediaGrants.shared.file(for: url) == file)

        let (refusedFolder, refusedFile, _) = try Self.clip(100)
        defer { try? FileManager.default.removeItem(at: refusedFolder) }
        let refused = Task { false }
        let refusedURL = try #require(URL(string: AgentPaneMediaGrants.src(AgentPaneMediaGrants.shared.grant(refusedFile, until: refused), on: AgentPaneMediaGrants.pageOrigin)))
        let refusedRequest = try #require(PageSchemeHandler.dynamicRequest(for: refusedURL, page: .agent))
        let refusedRead = try #require(PageSchemeHandler.detachedResponse(to: refusedRequest, range: "bytes=0-9", source: AgentPageResources(session: { nil }, allowed: { false })))
        #expect(await refusedRead().status == 404)
        AgentPaneMediaGrants.shared.settle(refusedFile, passed: false)
        #expect(AgentPaneMediaGrants.shared.file(for: refusedURL) == nil)
    }
}
