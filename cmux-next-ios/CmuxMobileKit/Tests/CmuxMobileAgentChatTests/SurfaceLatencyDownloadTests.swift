import CmuxMobileTransport
import CmuxSurfaceLatency
import Foundation
import Testing
@testable import CmuxMobileArtifacts

/// The `download` latency surface (cmux-next-ios/docs/OBSERVABILITY.md): one record per real read
/// of a Mac file for preview, with its bytes.
@Suite struct SurfaceLatencyDownloadTests {
    @Test func aReadFileIsOneDownloadSampleWithItsBytes() async throws {
        let sink = LatencyTestSink()
        let store = PreviewStorageTests.store()
        defer { try? FileManager.default.removeItem(at: store.root) }
        let artifact = TerminalArtifact(reference: "/demo/sample.pdf", kind: .pdf)
        let link = PreviewStorageTests.Link(PreviewStorageTests.Channel([Data("{\"size\":3}".utf8), Data([1, 2, 3])]))
        let file = try await LinkFileArtifactSource.read(path: artifact.reference, over: link, macName: "Mac", for: artifact,
                                                         capacity: { _ in Int64.max }, store: store, latency: sink.reporter)
        defer { withExtendedLifetime(file) {} }
        #expect(sink.samples.map(\.surface) == [.download])
        #expect(sink.samples.map(\.op) == ["file_preview"])
        #expect(sink.samples.map(\.outcome) == [.ok])
        #expect(sink.summaryList.first?.latencyNumber("bytes") == 3)
    }

    @Test func aRefusedReadIsAFailureWithNoBytes() async throws {
        let sink = LatencyTestSink()
        let store = PreviewStorageTests.store()
        defer { try? FileManager.default.removeItem(at: store.root) }
        let artifact = TerminalArtifact(reference: "/demo/sample.pdf", kind: .pdf)
        let size: Int64 = 8 << 30
        let link = PreviewStorageTests.Link(PreviewStorageTests.Channel([Data("{\"size\":\(size)}".utf8), Data([1])]))
        await #expect(throws: (any Error).self) {
            _ = try await LinkFileArtifactSource.read(path: artifact.reference, over: link, macName: "Mac", for: artifact,
                                                      capacity: { _ in 1 }, store: store, latency: sink.reporter)
        }
        #expect(sink.samples.map(\.outcome) == [.fail])
        #expect(sink.summaryList.isEmpty)
    }
}
