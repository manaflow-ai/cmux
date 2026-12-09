@testable import CmuxNextControl
import CmuxNextSettings
import Darwin
import Foundation
import Testing

/// The socket's compatibility link (`/tmp/cmux-debug-<tag>.sock` for a tagged DEV build): what an app finds at
/// the link's path when it starts, and what it does with it.
@Suite(.serialized) struct ControlSocketCompatibilityLinkTests {
    func makeServer(path: String, link: String) throws -> ControlSocketServer {
        let router = ControlRouter(identity: testIdentity(), executor: RecordingExecutor(), configuration: .loadTolerant)
        router.updateCatalog(sampleCatalog())
        let server = ControlSocketServer(
            configuration: .init(path: path, accessMode: .automation, compatibilityLink: link),
            router: router
        )
        try server.start()
        return server
    }

    /// A socket file nothing listens on, as a crashed or quit app leaves it.
    func staleSocket(at path: String) {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: path.utf8)
            buffer[path.utf8.count] = 0
        }
        _ = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        close(descriptor)
    }

    func destination(_ link: String) -> String? {
        try? FileManager.default.destinationOfSymbolicLink(atPath: link)
    }

    @Test func aLinkToTheSocketsOldDeadPathIsMovedToItsNewOne() throws {
        // gcp-default-1121, 2026-11-28: the link a build from before #53567 made pointed at
        // ~/.local/state/cmux/cmux-debug-<tag>.sock. After the move the app listened at
        // ~/.local/state/cmux-next/..., kept the old link ("something else is at"), and review.sh's
        // connect to /tmp/cmux-debug-<tag>.sock was refused while the app ran.
        let old = temporarySocketPath()
        staleSocket(at: old)
        defer { unlink(old) }
        let link = temporarySocketPath()
        #expect(symlink(old, link) == 0)
        defer { unlink(link) }
        let path = temporarySocketPath()
        let server = try makeServer(path: path, link: link)
        defer { server.stop() }
        #expect(destination(link) == path)
        #expect(try LineClient(path: link).send("ping") == "PONG")
        #expect(access(old, F_OK) == 0, "only the link moves: the file it pointed at is never touched")
    }

    @Test func aLinkToNothingIsMovedToo() throws {
        let link = temporarySocketPath()
        #expect(symlink(temporarySocketPath(), link) == 0)
        defer { unlink(link) }
        let path = temporarySocketPath()
        let server = try makeServer(path: path, link: link)
        defer { server.stop() }
        #expect(destination(link) == path)
        #expect(try LineClient(path: link).send("ping") == "PONG")
    }

    @Test func aLinkThroughWhichAnotherAppAnswersStays() throws {
        // An older build of the same tag that still runs keeps its link until it quits.
        let otherPath = temporarySocketPath()
        let other = try makeServer(path: otherPath, link: temporarySocketPath())
        defer { other.stop() }
        let link = temporarySocketPath()
        #expect(symlink(otherPath, link) == 0)
        defer { unlink(link) }
        let server = try makeServer(path: temporarySocketPath(), link: link)
        defer { server.stop() }
        #expect(destination(link) == otherPath)
        #expect(try LineClient(path: link).send("ping") == "PONG", "still the other app's")
    }

    @Test func aRegularFileAtTheLinksPathStays() throws {
        let link = temporarySocketPath()
        FileManager.default.createFile(atPath: link, contents: Data("keep".utf8))
        defer { unlink(link) }
        let server = try makeServer(path: temporarySocketPath(), link: link)
        defer { server.stop() }
        #expect(destination(link) == nil)
        #expect(FileManager.default.contents(atPath: link) == Data("keep".utf8))
    }

    @Test func aStaleSocketAtTheLinksPathGivesWayAsBefore() throws {
        let link = temporarySocketPath()
        staleSocket(at: link)
        defer { unlink(link) }
        let path = temporarySocketPath()
        let server = try makeServer(path: path, link: link)
        defer { server.stop() }
        #expect(destination(link) == path)
    }
}
