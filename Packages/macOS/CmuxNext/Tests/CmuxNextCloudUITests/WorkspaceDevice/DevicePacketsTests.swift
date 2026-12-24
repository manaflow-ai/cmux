@testable import CmuxNextCloudUI
import Foundation
import Testing

struct DevicePacketsTests {
    @Test func readsMultibyteStringsAcrossPipeBoundaries() throws {
        let wire = Data("first\n🐦\n\nlast\n".utf8)
        let expected = ["first", "🐦", "last"].map { Data($0.utf8) }
        for cut in 0...wire.count {
            var stream = DevicePackets()
            var lines = try stream.append(wire.prefix(cut))
            lines += try stream.append(wire.dropFirst(cut))
            #expect(lines == expected)
        }
    }

    @Test func stopsBeforeOverlongPacketCanDispatch() throws {
        var stream = DevicePackets(limit: 3)
        #expect(try stream.append(Data("abc\nab".utf8)) == [Data("abc".utf8)])
        #expect(throws: CocoaError.self) { try stream.append(Data("cd\n".utf8)) }
    }
}
