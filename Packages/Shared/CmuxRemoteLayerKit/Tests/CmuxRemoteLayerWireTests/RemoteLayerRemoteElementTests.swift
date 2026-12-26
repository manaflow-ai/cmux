import AppKit
import Darwin
import Testing
@testable import CmuxRemoteLayerWire

/// A token comes from the other process: one that does not read, or that names a third process, is no element.
@Suite("Elements of another process") @MainActor
struct RemoteLayerRemoteElementTests {
    @Test("a token reads back as an element of the process that made it, and of no other")
    func ownerIsChecked() throws {
        _ = NSApplication.shared
        let token = try #require(RemoteLayerRemoteElement.token(for: NSView()))
        #expect(RemoteLayerRemoteElement(token: token, of: getpid()) != nil)
        #expect(RemoteLayerRemoteElement(token: token, of: getppid()) == nil)
        #expect(RemoteLayerRemoteElement(token: token, of: 0) == nil)
    }

    @Test("a token that is empty, cut, too long or noise is no element")
    func unreadable() throws {
        _ = NSApplication.shared
        let token = try #require(RemoteLayerRemoteElement.token(for: NSView()))
        for length in 0..<12 { #expect(RemoteLayerRemoteElement(token: token.prefix(length), of: getpid()) == nil) }
        #expect(RemoteLayerRemoteElement(token: token + Data(count: RemoteLayerRemoteElement.maxToken), of: getpid()) == nil)
        #expect(RemoteLayerRemoteElement(token: Data(repeating: 0xFF, count: 20), of: getpid()) == nil)
    }
}
