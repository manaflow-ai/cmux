import CmuxNextCompat
import CmuxNextDesignTokens
import Testing

/// A layout reads the design core's kept replies (`Metrics.memo.core`, a `DesignCore.Cache`) many times a frame:
/// traffic-light placement, window corner, tiling mask, corner flush, top-row spacing. The cache keyed each reply by
/// its request's JSON, so every hit still built a JSONEncoder and encoded the request: 4.6% of a window resize step's
/// main thread in try5's window drags on the other Mac (2026-12-02). A Hashable request is its own key: a hit hashes
/// it and never encodes it, and only a miss encodes once to ask the core.
@Suite struct DesignCoreCacheTypedKeyTests {
    private static let op = "window.trafficLightsTilingMask"

    @Test func aHashableRequestIsEncodedOnlyWhenTheCoreIsAsked() async {
        let cache = DesignCore.Cache()
        let encodes = EncodeCount()
        let meter = BridgeByteMeter()
        var answers: [UInt] = []
        await BridgeByteMeter.$current.withValue(meter) {
            for _ in 0..<30 {
                answers.append(cache.value(Self.op, CountedMask(mask: 0x8001, encodes: encodes), else: UInt.max))
            }
        }
        #expect(meter.reading.ops["design.\(Self.op)"]?.calls == 1, "SETUP: the core answered the first read and only it")
        #expect(!answers.contains(UInt.max), "SETUP: no read fell back")
        #expect(Set(answers).count == 1)
        #expect(encodes.value == 1, "30 reads of one request encoded it \(encodes.value) times")
    }

    @Test func anotherRequestAsksTheCoreOnceAndGetsTheCoresOwnAnswer() throws {
        let cache = DesignCore.Cache()
        let encodes = EncodeCount()
        let tiled = cache.value(Self.op, CountedMask(mask: 0x8001, encodes: encodes), else: UInt.max)
        let plain = cache.value(Self.op, CountedMask(mask: 0x0001, encodes: encodes), else: UInt.max)
        #expect(encodes.value == 2, "two distinct requests encoded \(encodes.value) times")
        // Each kept answer is the core's own for that request.
        #expect(tiled == (try DesignCore.call(Self.op, ["mask": UInt(0x8001)], as: UInt.self)))
        #expect(plain == (try DesignCore.call(Self.op, ["mask": UInt(0x0001)], as: UInt.self)))
        // The first request again: its kept answer, not the other request's, and no encode.
        #expect(cache.value(Self.op, CountedMask(mask: 0x8001, encodes: encodes), else: UInt.max) == tiled)
        #expect(encodes.value == 2)
    }

    /// An optional reply (`wallpaper.accentHue` answers a color or null) is asked of the core on a miss: the miss's
    /// `nil` lookup cast to an Optional Reply succeeded as `.some(nil)`, so every first read answered nil without the
    /// core and Art Color lost every work's hue (ArtAccentTests on the feat tip, since #72683).
    @Test func anOptionalReplyIsAskedOfTheCoreOnAMiss() throws {
        let cache = DesignCore.Cache()
        let blue: [String: UInt8] = ["r": 40, "g": 40, "b": 200], gray: [String: UInt8] = ["r": 128, "g": 128, "b": 128]
        let request = ["palette": [gray, blue]]
        let keyed = cache.value("wallpaper.accentHue", request, as: [String: UInt8]?.self, else: nil)
        #expect(keyed == blue, "the core's hue, not a cached nil from the miss")
        #expect(cache.value("wallpaper.accentHue", request, as: [String: UInt8]?.self, else: nil) == blue, "and kept")
        let none = cache.value("wallpaper.accentHue", ["palette": [gray]], as: [String: UInt8]?.self, else: blue)
        #expect(none == nil, "a null reply is the core's answer too")
    }
}

/// How many times the requests sharing it were encoded.
private nonisolated final class EncodeCount: Sendable {
    private let count = Mutex(0)
    func bump() { count.withLock { $0 += 1 } }
    var value: Int { count.withLock { $0 } }
}

/// `window.trafficLightsTilingMask`'s request (`{mask}`), counting its encodes. Equal masks are equal requests.
private nonisolated struct CountedMask: Encodable, Hashable, Sendable {
    let mask: UInt
    let encodes: EncodeCount

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.mask == rhs.mask }
    func hash(into hasher: inout Hasher) { hasher.combine(mask) }

    private enum CodingKeys: String, CodingKey { case mask }

    func encode(to encoder: any Encoder) throws {
        encodes.bump()
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(mask, forKey: .mask)
    }
}
