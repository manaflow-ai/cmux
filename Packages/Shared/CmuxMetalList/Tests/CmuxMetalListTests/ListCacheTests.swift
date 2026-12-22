@testable import CmuxMetalList
@testable import CmuxMetalListCore
import CoreGraphics
import CoreText
import Testing

@Suite struct ListCacheTests {
    @Test func evictsTheLeastRecentlyUsedOverTheByteCap() {
        let cache = ListLRUCache<String, Int>(limits: .init(bytes: 100, count: 100))
        var evicted: [String] = []
        cache.onEvict = { key, _ in evicted.append(key) }
        for index in 0..<10 { cache.insert(index, for: "k\(index)", cost: 10) }
        #expect(cache.totalCost == 100 && evicted.isEmpty)
        _ = cache.value(for: "k0") // k0 is now the most recently used
        cache.insert(10, for: "k10", cost: 10)
        // Over the cap: down to 90 bytes, oldest first, never k0.
        #expect(cache.totalCost <= 90)
        #expect(evicted.first == "k1")
        #expect(cache.contains("k0") && cache.contains("k10"))
        #expect(cache.evictions == evicted.count)
    }

    @Test func evictsOverTheCountCapAndKeepsWhatThisPassUsed() {
        let cache = ListLRUCache<Int, Int>(limits: .init(bytes: .max, count: 10))
        for index in 0..<10 { cache.insert(index, for: index, cost: 1) }
        cache.beginPass()
        for index in 0..<10 { _ = cache.value(for: index) }
        // Everything is in use by this pass: nothing can go, even over the cap.
        cache.insert(10, for: 10, cost: 1)
        #expect(cache.count == 11)
        cache.beginPass()
        _ = cache.value(for: 3)
        cache.trim()
        #expect(cache.count <= 9)
        #expect(cache.contains(3))
        // Lowering the limits trims at once.
        cache.limits = .init(bytes: .max, count: 2)
        #expect(cache.count <= 2)
    }

    @Test func replacingAndRemovingKeepTheTotalRight() {
        let cache = ListLRUCache<String, Int>(limits: .init(bytes: 1_000, count: 10))
        cache.insert(1, for: "a", cost: 300)
        cache.insert(2, for: "a", cost: 100)
        #expect(cache.totalCost == 100 && cache.count == 1)
        cache.removeValue(for: "a")
        #expect(cache.totalCost == 0 && cache.count == 0 && cache.evictions == 0)
    }

    /// Host images stay under the surface's limits however many a host hands it, and one evicted comes back from
    /// the provider when it is drawn again.
    @MainActor @Test func hostImagesStayUnderTheLimitsAndComeBackFromTheProvider() throws {
        let surface = try #require(ListSurface(presenter: ListFixturePresenter(), motion: .none, scale: 2))
        surface.imageCacheLimits = .init(bytes: 4 * 64 * 64 * 4, count: 100)
        func picture() -> CGImage {
            let context = CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 64 * 4,
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                    bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue)!
            context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
            return context.makeImage()!
        }
        for index in 0..<50 {
            surface.renderer.atlas.beginFrame()
            surface.setImage(picture(), forKey: "avatar-\(index)")
        }
        let usage = surface.imageCacheUsage
        #expect(usage.bytes <= 4 * 64 * 64 * 4)
        #expect(usage.count <= 4)
        #expect(usage.evictions >= 46)

        var asked: [String] = []
        surface.imageProvider = { key in asked.append(key); return picture() }
        surface.renderer.atlas.beginFrame()
        #expect(surface.renderer.atlas.image("avatar-0") != nil)
        #expect(asked == ["avatar-0"])
        // Held again now: the next draw does not ask.
        #expect(surface.renderer.atlas.image("avatar-0") != nil)
        #expect(asked == ["avatar-0"])
    }
}

/// A recorded stretch of drawing replays as drawn: the same items with their glyphs, after whatever the builder holds.
@Suite struct ListDisplayRecordingTests {
    private func builder() -> ListDisplayBuilder {
        ListDisplayBuilder(context: ListLayoutContext(width: 300, scale: 2, appearance: ListAppearance(), fonts: ListFontRegistry()))
    }

    private func draw(_ b: inout ListDisplayBuilder, _ title: String) {
        let font = CTFontCreateWithName("Helvetica" as CFString, 13, nil)
        b.clip(CGRect(x: 0, y: 0, width: 300, height: 28)) { b in
            b.rect(CGRect(x: 4, y: 2, width: 292, height: 24), fill: ListColor(hex: 0x336699), radius: 6)
            b.text(b.line(title, font: font, maxWidth: 200), at: CGPoint(x: 12, y: 18), color: ListColor(hex: 0xFFFFFF), name: "title")
            b.region("close", CGRect(x: 270, y: 4, width: 20, height: 20))
        }
    }

    @Test func aReplayAddsWhatTheRecordingDrew() {
        var drawn = builder()
        draw(&drawn, "a workspace")
        let expected = drawn.finish(key: ListLayoutKey(contentHash: 0, width: 300, scale: 2, appearance: ListAppearance(), state: []), height: 28)

        var recorder = builder()
        draw(&recorder, "something before it")
        let recording = recorder.record { draw(&$0, "a workspace") }

        var replayed = builder()
        draw(&replayed, "something else before it")
        let glyphBase = replayed.glyphs.count, itemBase = replayed.items.count
        replayed.replay(recording)
        let tail = Array(replayed.items[itemBase...])
        #expect(tail.count == expected.items.count && Array(replayed.glyphs[glyphBase...]) == expected.glyphs)
        for (item, original) in zip(tail, expected.items) {
            #expect(item.kind == original.kind && item.frame == original.frame && item.clip == original.clip)
            #expect(item.glyphRange == (original.glyphRange.isEmpty ? original.glyphRange
                : (original.glyphRange.lowerBound + glyphBase)..<(original.glyphRange.upperBound + glyphBase)))
        }
        #expect(replayed.textFrames["title"] == expected.textFrames["title"])
        #expect(replayed.regions.suffix(1).map(\.name) == ["close"])
        #expect(recording.cost > 0)
    }
}

/// The drawables in use: a frame waits a tick when every one is (it would block the main thread in `nextDrawable`), and
/// a present that never comes cannot stop the frames. Regression: the Mac sidebar's over-list fling waited in
/// `nextDrawable` for 344 of its main thread's 2,630 busy samples (n500 on cmux19).
@Suite struct ListDrawableGateTests {
    @Test func aFrameWaitsWhileEveryDrawableIsInUse() {
        let gate = ListDrawableGate(limit: 2, patience: 0.1)
        #expect(gate.isOpen(now: 0))
        gate.took(now: 0)
        #expect(gate.isOpen(now: 0.001), "one drawable queued: the next one is free")
        gate.took(now: 0.002)
        #expect(!gate.isOpen(now: 0.003), "two queued: the next one would wait for the screen")
        gate.shown()
        #expect(gate.isOpen(now: 0.004), "one reached the screen: one is free again")
        #expect(gate.count == 1)
    }

    @Test func aPresentThatNeverComesOpensTheGateAgain() {
        let gate = ListDrawableGate(limit: 2, patience: 0.1)
        gate.took(now: 1)
        gate.took(now: 1.01)
        #expect(!gate.isOpen(now: 1.05))
        #expect(gate.isOpen(now: 1.2), "no present came for 0.19 s: the gate opened")
        #expect(gate.count == 0)
        gate.shown()
        #expect(gate.count == 0, "a late present does not go below zero")
    }

    /// The renderer's waits for a drawable are kept for the bench: the longest, and how many passed 50 ms, since the
    /// last time they were read. A fold on cmux23 (r19) showed no new Metal frame for 1.06 s while today's views moved;
    /// the main thread's frame times do not see a wait on the render thread.
    @Test func theLongestWaitForADrawableIsKeptUntilRead() {
        let gate = ListDrawableGate()
        let none = gate.takeWaits()
        #expect(none.longestMs == 0 && none.over50 == 0)
        gate.waited(0.2)
        gate.waited(1_040)
        gate.waited(60)
        let waits = gate.takeWaits()
        #expect(waits.longestMs == 1_040)
        #expect(waits.over50 == 2)
        let again = gate.takeWaits()
        #expect(again.longestMs == 0 && again.over50 == 0, "reading the waits starts them again")
    }
}
