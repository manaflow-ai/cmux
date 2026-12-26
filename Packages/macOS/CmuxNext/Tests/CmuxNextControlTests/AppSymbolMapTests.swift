@testable import CmuxNextControl
import Foundation
import Testing

struct AppSymbolMapTests {
    private static func leb128(_ value: UInt) -> [UInt8] {
        var remaining = value
        var out: [UInt8] = []
        while true {
            let byte = UInt8(remaining & 0x7F)
            remaining >>= 7
            out.append(byte | (remaining != 0 ? 0x80 : 0))
            if remaining == 0 { return out }
        }
    }

    private static func makeMap(
        magic: String,
        algorithm: NSData.CompressionAlgorithm,
        sharedPrefixes: Bool,
        uuid: UUID,
        symbols: [(UInt, String)]
    ) throws -> Data {
        var body = Data()
        var count = UInt32(symbols.count).littleEndian
        body.append(Data(bytes: &count, count: 4))
        var previousOffset: UInt = 0
        for (offset, _) in symbols {
            body.append(contentsOf: leb128(offset - previousOffset))
            previousOffset = offset
        }
        if sharedPrefixes {
            var shared: [UInt8] = []
            var rests: [UInt8] = []
            var previous: [UInt8] = []
            for (_, name) in symbols {
                let bytes = Array(name.utf8)
                var prefix = 0
                let limit = min(bytes.count, previous.count, 255)
                while prefix < limit && bytes[prefix] == previous[prefix] {
                    prefix += 1
                }
                shared.append(UInt8(prefix))
                rests.append(contentsOf: bytes[prefix...])
                rests.append(0)
                previous = bytes
            }
            body.append(contentsOf: shared)
            body.append(contentsOf: rests)
        } else {
            let joined = symbols.map(\.1).joined(separator: "\0")
            body.append(contentsOf: joined.utf8)
        }
        let compressed = try (body as NSData).compressed(using: algorithm) as Data
        var file = Data(magic.utf8)
        var sliceCount = UInt32(1).littleEndian
        file.append(Data(bytes: &sliceCount, count: 4))
        withUnsafeBytes(of: uuid.uuid) { file.append(contentsOf: $0) }
        var payloadSize = UInt32(compressed.count).littleEndian
        file.append(Data(bytes: &payloadSize, count: 4))
        file.append(compressed)
        return file
    }

    @Test func decodesCMXSYM3LZMACMXYSM2AndLegacyCMXSYM1() throws {
        let uuid = UUID()
        let symbols: [(UInt, String)] = [
            (0x1000, "$s11CmuxNextApp3runyyF"),
            (0x1200, "$s11CmuxNextApp4stopyyF"),
            (0x1600, "_ZN4cmux4main\u{01}"),
            (0x2000, ""),
        ]
        let v3 = try Self.makeMap(magic: "CMXSYM3\0", algorithm: .lzma, sharedPrefixes: true, uuid: uuid, symbols: symbols)
        let mapV3 = try #require(AppSymbolMap(data: v3, uuid: uuid))
        #expect(mapV3.function(at: 0x1000)?.name == "$s11CmuxNextApp3runyyF")
        #expect(mapV3.function(at: 0x1234)?.name == "$s11CmuxNextApp4stopyyF")
        #expect(mapV3.function(at: 0x1234)?.offset == 0x34)
        #expect(mapV3.function(at: 0x1600)?.name == "_ZN4cmux4main17h0000000000000000E")
        #expect(mapV3.function(at: 0x2000) == nil)
        #expect(AppSymbolMap(data: v3, uuid: UUID()) == nil)

        let v2 = try Self.makeMap(magic: "CMXSYM2\0", algorithm: .zlib, sharedPrefixes: true, uuid: uuid, symbols: symbols)
        let mapV2 = try #require(AppSymbolMap(data: v2, uuid: uuid))
        #expect(mapV2.function(at: 0x1234)?.name == "$s11CmuxNextApp4stopyyF")
        #expect(mapV2.function(at: 0x1600)?.name == "_ZN4cmux4main17h0000000000000000E")

        let legacySymbols: [(UInt, String)] = [
            (0x1000, "$s11CmuxNextApp3runyyF"),
            (0x1200, "main"),
            (0x2000, ""),
        ]
        let v1 = try Self.makeMap(magic: "CMXSYM1\0", algorithm: .zlib, sharedPrefixes: false, uuid: uuid, symbols: legacySymbols)
        let mapV1 = try #require(AppSymbolMap(data: v1, uuid: uuid))
        #expect(mapV1.function(at: 0x1250)?.name == "main")
        #expect(mapV1.function(at: 0x1250)?.offset == 0x50)
        #expect(mapV1.function(at: 0x2000) == nil)
    }

    @Test func rejectsCorruptCMXSYM3Payload() {
        let uuid = UUID()
        var corrupt = Data("CMXSYM3\0".utf8)
        var count = UInt32(1).littleEndian
        corrupt.append(Data(bytes: &count, count: 4))
        withUnsafeBytes(of: uuid.uuid) { corrupt.append(contentsOf: $0) }
        var size = UInt32(8).littleEndian
        corrupt.append(Data(bytes: &size, count: 4))
        corrupt.append(Data("not-xz!!".utf8))
        #expect(AppSymbolMap(data: corrupt, uuid: uuid) == nil)
    }
}
