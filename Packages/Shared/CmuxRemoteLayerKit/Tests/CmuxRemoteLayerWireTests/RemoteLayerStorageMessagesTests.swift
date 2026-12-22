import Foundation
import Testing
@testable import CmuxRemoteLayerWire

/// Storage and tab identity on the wire: additions an older peer skips.
@Suite struct RemoteLayerStorageMessagesTests {
    static let contents = M.StorageContents(values: ["count": 3, "note": "a", "list": [1, nil, true]], directory: "/tmp/x")

    @Test(arguments: [
        RemoteLayerMessage.storage(.init(scope: .instance, contents: contents, instance: "tab_1", link: "cmux://tab/tab_1")),
        .storageSet(.init(id: 4, scope: .shared, changes: ["gone": nil, "kept": ["a": 1.5]])),
        .storageResult(.init(id: 4, scope: .shared, code: "storage_full", message: "full")),
        .storageChanged(.init(scope: .instance, changes: ["count": nil])),
        .ready(.init(pid: 1, name: "n", storage: true)),
    ])
    func roundTrips(_ message: RemoteLayerMessage) throws {
        #expect(try roundTrip(message) == [message])
        #expect(try jsonObject(message)["t"] as? String == message.type)
        // In a pane's envelope too, as an instance's travel.
        #expect(try roundTrip(.surface(id: "s", message: message)) == [.surface(id: "s", message: message)])
    }

    @Test func aSurfaceOpensWithItsTabAndWhatItSaved() throws {
        var open = M.SurfaceOpen(id: "s", geometry: .init(width: 1, height: 1, screenX: 0, screenY: 0, scale: 1),
                                 appearance: .init(dark: true, background: "#000000", foreground: "#ffffff", accent: "#ff0000"),
                                 focus: .init(focused: true))
        // An older cmux's: no new key at all.
        #expect(Set(try jsonObject(.surfaceOpen(open)).keys) == ["t", "id", "geometry", "appearance", "focus", "args"])
        #expect(try roundTrip(.surfaceOpen(open)) == [.surfaceOpen(open)])
        (open.instance, open.link, open.storage) = ("tab_1", "cmux://tab/tab_1", Self.contents)
        #expect(try roundTrip(.surfaceOpen(open)) == [.surfaceOpen(open)])
    }

    @Test func aChannelClosesOnceItsLastWordsAreSent() async throws {
        let (a, b) = try makeSocketPair()
        let long = RemoteLayerMessage.title(.init(text: String(repeating: "x", count: 2_000_000)))
        let closing = RemoteLayerChannel(fd: a, queue: DispatchQueue(label: "test.closing"), onMessage: { _ in }, onClose: { _ in })
        #expect(closing.send(long))
        closing.closeWhenSent()
        // The peer starts to read only now: the message is far past the socket's buffer.
        let (messages, end) = AsyncStream<RemoteLayerMessage>.makeStream()
        let reader = RemoteLayerChannel(fd: b, queue: DispatchQueue(label: "test.reader"), onMessage: { end.yield($0) },
                                        onClose: { _ in end.finish() })
        var received: [RemoteLayerMessage] = []
        for await message in messages { received.append(message) }
        #expect(received == [long])
        #expect(closing.isClosed)
        withExtendedLifetime(reader) {}
    }
}
