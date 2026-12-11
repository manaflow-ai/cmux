import CmuxMobileTransport
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import Observation
import Testing
import VideoToolbox
@testable import CmuxMobileBrowserStream

/// A streamed page's color around the picture (under the top bar, the tab strip's light or dark, the
/// fill below and beside the page) is the page's own background, the one the Mac reads from the page
/// (`rb.page` `background`: `<html>`'s background, else `<body>`'s, else `theme-color`), never the
/// color of whatever the frames show along their top. Aziz, 2026-12-07: "it changes colors a lot. it
/// should be a consistent background based off of the html property for the page's background."
///
/// Each test drives a model with real H.264 whose top rows change (a dark header that scrolls in and
/// out over a white body) and reads `topColor` and every value it took.
@MainActor @Suite(.serialized) struct PageBackgroundTests {
    typealias RGB = (r: UInt8, g: UInt8, b: UInt8)
    static let white: RGB = (255, 255, 255)
    static let header: RGB = (0x1a, 0x1d, 0x2e)
    static let hero: RGB = (0xc0, 0x30, 0x30)
    static let blue: RGB = (0x20, 0x50, 0xd0)

    func settle() async { for _ in 0..<40 { await Task.yield() } }

    func model() async throws -> (StreamedBrowserModel, FakeStream, any BrowserStreamSink) {
        let stream = FakeStream()
        let box = SinkBox()
        let model = StreamedBrowserModel(tab: "bg", url: nil) { sink in
            box.lock.withLock { box.sinks.append(sink) }
            return stream
        }
        // Stalls are StallTests' to check: the watchdog's real ticks would reopen the stream here.
        model.watchdogTick = { throw CancellationError() }
        model.setVisible(true)
        model.layout(points: CGSize(width: 402, height: 700), screenScale: 3)
        for _ in 0..<200 where box.last == nil { try? await Task.sleep(for: .milliseconds(5)) }
        let sink = try #require(box.last)
        sink.browserMessage(Data(#"{"t":"welcome","caps":[]}"#.utf8))
        await settle()
        return (model, stream, sink)
    }

    func host(_ sink: any BrowserStreamSink, _ json: String) async {
        sink.browserMessage(Data(json.utf8))
        await settle()
    }

    /// Every value `topColor` took after `watch`, as `#rrggbb` (nil: `-`).
    @MainActor final class ColorLog {
        var values: [String] = []
        func watch(_ model: StreamedBrowserModel) {
            withObservationTracking { _ = model.topColor } onChange: { [weak self, weak model] in
                Task { @MainActor in
                    guard let self, let model else { return }
                    self.values.append(PageBackgroundTests.hex(model.topColor))
                    self.watch(model)
                }
            }
        }
    }

    static func components(_ color: CGColor?) -> (Double, Double, Double)? {
        guard let color, let srgb = CGColorSpace(name: CGColorSpace.sRGB),
              let c = color.converted(to: srgb, intent: .defaultIntent, options: nil)?.components, c.count >= 3 else { return nil }
        return (Double(c[0]), Double(c[1]), Double(c[2]))
    }

    static func hex(_ color: CGColor?) -> String {
        guard let (r, g, b) = components(color) else { return "-" }
        func byte(_ v: Double) -> Int { Int((max(0, min(1, v)) * 255).rounded()) }
        return String(format: "#%02x%02x%02x", byte(r), byte(g), byte(b))
    }

    /// Within `tolerance` of `rgb` in every channel (a color read back from H.264).
    static func near(_ color: CGColor?, _ rgb: RGB, tolerance: Double = 0.07) -> Bool {
        guard let (r, g, b) = components(color) else { return false }
        return abs(r - Double(rgb.r) / 255) <= tolerance && abs(g - Double(rgb.g) / 255) <= tolerance
            && abs(b - Double(rgb.b) / 255) <= tolerance
    }

    /// Real H.264 of a page `width`x`height`: the top `bands[n]` color over the top quarter of frame n,
    /// a white body below it. Frame 0 is a keyframe.
    static func encode(tops: [RGB], width: Int32 = 320, height: Int32 = 240) throws -> [Data] {
        var created: VTCompressionSession?
        let status = VTCompressionSessionCreate(allocator: nil, width: width, height: height, codecType: kCMVideoCodecType_H264,
                                                encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil,
                                                outputCallback: nil, refcon: nil, compressionSessionOut: &created)
        let session = try #require(status == noErr ? created : nil)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        let collected = DecoderTests.Collected()
        for (n, top) in tops.enumerated() {
            var pixels: CVPixelBuffer?
            CVPixelBufferCreate(nil, Int(width), Int(height), kCVPixelFormatType_32BGRA, nil, &pixels)
            let buffer = try #require(pixels)
            CVPixelBufferLockBaseAddress(buffer, [])
            let base = try #require(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
            let row = CVPixelBufferGetBytesPerRow(buffer)
            for y in 0..<Int(height) {
                let color = y < Int(height) / 4 ? top : white
                for x in 0..<Int(width) {
                    let i = y * row + x * 4
                    base[i] = color.b
                    base[i + 1] = color.g
                    base[i + 2] = color.r
                    base[i + 3] = 255
                }
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            let properties: CFDictionary? = n == 0 ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
            VTCompressionSessionEncodeFrame(session, imageBuffer: buffer, presentationTimeStamp: CMTime(value: Int64(n), timescale: 30),
                                            duration: .invalid, frameProperties: properties, infoFlagsOut: nil) { _, _, sample in
                guard let sample else { return }
                collected.lock.withLock { collected.units.append(DecoderTests.annexB(sample)) }
            }
        }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        VTCompressionSessionInvalidate(session)
        return collected.lock.withLock { collected.units }
    }

    /// Sends `units` as the Mac's frames and waits until the page showed them all.
    func play(_ units: [Data], from first: UInt32 = 0, into sink: any BrowserStreamSink, model: StreamedBrowserModel) async throws {
        let before = model.meter.frames
        for (n, unit) in units.enumerated() {
            sink.browserFrame(BrowserStreamFrame(stream: 0, frame: first + UInt32(n), keyframe: n == 0, accessUnit: unit,
                                                 captureMicros: 0, receivedMicros: 0, ageMicros: nil))
        }
        for _ in 0..<400 where model.meter.frames < before + UInt64(units.count) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.meter.frames >= before + UInt64(units.count), "the page showed every frame")
        await settle()
    }

    /// Sends `units` one at a time, each once the page showed the one before (so anything the model
    /// asks of the decoder after a picture lands before the next picture).
    func playEach(_ units: [Data], from first: UInt32 = 0, into sink: any BrowserStreamSink, model: StreamedBrowserModel) async throws {
        for (n, unit) in units.enumerated() {
            try await play([unit], from: first + UInt32(n), into: sink, model: model)
        }
    }

    /// A page with a dark header that scrolls in and out over a white body (its frames' top rows
    /// alternate dark and white): the color around the page is the page's background, white, and it
    /// never takes the header's color.
    @Test(.timeLimit(.minutes(1))) func framesWhoseTopRowChangesKeepThePagesBackground() async throws {
        let (model, _, sink) = try await model()
        let log = ColorLog()
        log.watch(model)
        await host(sink, ##"{"t":"rb.page","url":"https://news.example.test/","title":"News","loading":false,"can_go_back":false,"can_go_forward":false,"background":"#ffffff"}"##)
        let units = try Self.encode(tops: [Self.header, Self.white, Self.header, Self.white, Self.header, Self.white, Self.header, Self.header])
        try #require(units.count == 8)
        try await play(units, into: sink, model: model)
        #expect(Self.hex(model.topColor) == "#ffffff", "the page's background, not its header's (\(Self.hex(model.topColor)))")
        #expect(log.values == ["#ffffff"], "one color while the header scrolled: \(log.values)")
    }

    /// The page switches its theme at runtime (its `<html>` background changes): the color moves to
    /// the new background once, and the frames in between move nothing.
    @Test(.timeLimit(.minutes(1))) func aThemeSwitchMovesTheColorOnce() async throws {
        let (model, _, sink) = try await model()
        let log = ColorLog()
        log.watch(model)
        await host(sink, ##"{"t":"rb.page","url":"https://docs.example.test/","title":"Docs","loading":false,"can_go_back":false,"can_go_forward":false,"background":"#ffffff"}"##)
        try await play(try Self.encode(tops: [Self.header, Self.white, Self.header, Self.white]), into: sink, model: model)
        await host(sink, ##"{"t":"rb.page","url":"https://docs.example.test/","title":"Docs","loading":false,"can_go_back":false,"can_go_forward":false,"background":"#0d1117"}"##)
        try await play(try Self.encode(tops: [Self.header, Self.blue, Self.header, Self.blue]), from: 10, into: sink, model: model)
        #expect(Self.hex(model.topColor) == "#0d1117")
        #expect(log.values == ["#ffffff", "#0d1117"], "white, then the new theme's background, nothing else: \(log.values)")
    }

    /// A new document keeps the last page's color until the Mac reads the new one (`background`
    /// null while it loads): no flash to black or to a frame's color between two pages.
    @Test(.timeLimit(.minutes(1))) func aNewDocumentKeepsTheLastColorUntilItsOwnArrives() async throws {
        let (model, _, sink) = try await model()
        let log = ColorLog()
        log.watch(model)
        await host(sink, ##"{"t":"rb.page","url":"https://a.example.test/","title":"A","loading":false,"can_go_back":false,"can_go_forward":false,"background":"#ffffff"}"##)
        await host(sink, #"{"t":"rb.page","url":"https://b.example.test/","title":"","loading":true,"can_go_back":true,"can_go_forward":false,"background":null}"#)
        try await play(try Self.encode(tops: [Self.header, Self.hero, Self.header]), into: sink, model: model)
        #expect(Self.hex(model.topColor) == "#ffffff", "the last page's color while the next loads")
        await host(sink, ##"{"t":"rb.page","url":"https://b.example.test/","title":"B","loading":false,"can_go_back":true,"can_go_forward":false,"background":"#202124"}"##)
        #expect(Self.hex(model.topColor) == "#202124")
        #expect(log.values == ["#ffffff", "#202124"], "\(log.values)")
    }

    /// A new tab's first frames can come before the Mac's first `rb.page`: nothing is read from
    /// them, and the page's background is the first color the screen takes (not its header's, then
    /// the background).
    @Test(.timeLimit(.minutes(1))) func picturesBeforeTheFirstPageFactAreNotRead() async throws {
        let (model, _, sink) = try await model()
        let log = ColorLog()
        log.watch(model)
        try await playEach(try Self.encode(tops: [Self.header, Self.header, Self.white]), into: sink, model: model)
        #expect(model.topColor == nil, "no color from the frames before the page's facts (\(Self.hex(model.topColor)))")
        await host(sink, ##"{"t":"rb.page","url":"https://news.example.test/","title":"News","loading":false,"can_go_back":false,"can_go_forward":false,"background":"#ffffff"}"##)
        try await play(try Self.encode(tops: [Self.header, Self.white]), from: 10, into: sink, model: model)
        #expect(log.values == ["#ffffff"], "the page's background first and only: \(log.values)")
    }

    /// `rb.page`'s `background`: `#rrggbb` either case; null (supported, not known yet) and a key
    /// that is not there (a Mac from before it) are told apart; anything else is no color.
    @Test func theWireColorParses() throws {
        func page(_ background: String?) throws -> RemoteBrowserPage {
            let key = background.map { #","background":\#($0)"# } ?? ""
            let json = #"{"t":"rb.page","url":"https://a.test/","title":"","loading":false,"can_go_back":false,"can_go_forward":false\#(key)}"#
            let object = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
            return try #require(RemoteBrowserPage(json: object))
        }
        #expect(try page(##""#0D1117""##).background == RemoteBrowserColor(red: 0x0d, green: 0x11, blue: 0x17))
        #expect(try page(##""#ffffff""##).reportsBackground)
        let unknown = try page("null")
        #expect(unknown.reportsBackground && unknown.background == nil)
        let older = try page(nil)
        #expect(!older.reportsBackground && older.background == nil)
        for bad in [##""#fff""##, #""white""#, ##""#12345g""##, ##""#+12345""##, "12"] {
            #expect(try page(bad).background == nil, "\(bad)")
        }
        #expect(Self.hex(RemoteBrowserColor(red: 0x20, green: 0x21, blue: 0x24).cgColor) == "#202124")
    }

    /// A Mac from before `background` (its `rb.page` has no such key): the phone reads the page's top
    /// once per page load, from its newest picture when the load ends (or the first picture, when
    /// the load ended before any), and holds that color while the frames change.
    @Test(.timeLimit(.minutes(1))) func anOlderMacIsSampledOncePerNavigation() async throws {
        let (model, _, sink) = try await model()
        let log = ColorLog()
        log.watch(model)
        await host(sink, #"{"t":"rb.page","url":"https://old.example.test/","title":"Old","loading":false,"can_go_back":false,"can_go_forward":false}"#)
        try await play(try Self.encode(tops: [Self.hero, Self.header, Self.white, Self.header, Self.white, Self.header]), into: sink, model: model)
        #expect(Self.near(model.topColor, Self.hero), "the first picture's top after the load (\(Self.hex(model.topColor)))")
        #expect(log.values.count == 1, "one sample while the frames changed: \(log.values)")
        // The next page draws while it loads; its load ends with its top on screen.
        await host(sink, #"{"t":"rb.page","url":"https://old.example.test/next","title":"","loading":true,"can_go_back":true,"can_go_forward":false}"#)
        try await play(try Self.encode(tops: [Self.header, Self.blue]), from: 20, into: sink, model: model)
        await host(sink, #"{"t":"rb.page","url":"https://old.example.test/next","title":"Next","loading":false,"can_go_back":true,"can_go_forward":false}"#)
        try await play(try Self.encode(tops: [Self.header, Self.white, Self.header]), from: 30, into: sink, model: model)
        #expect(Self.near(model.topColor, Self.blue), "the next page's own sample (\(Self.hex(model.topColor)))")
        #expect(log.values.count == 2, "one sample per page: \(log.values)")
    }

    /// A page at rest sends no more frames: an older Mac's load that ends after the page's last
    /// frame reads that frame at once, not the next one (which comes only when the person scrolls).
    @Test(.timeLimit(.minutes(1))) func anOlderMacsLoadThatEndsAfterTheLastFrameReadsItAtOnce() async throws {
        let (model, _, sink) = try await model()
        await host(sink, #"{"t":"rb.page","url":"https://old.example.test/","title":"Old","loading":false,"can_go_back":false,"can_go_forward":false}"#)
        try await play(try Self.encode(tops: [Self.hero, Self.hero]), into: sink, model: model)
        await host(sink, #"{"t":"rb.page","url":"https://old.example.test/b","title":"","loading":true,"can_go_back":true,"can_go_forward":false}"#)
        try await play(try Self.encode(tops: [Self.blue, Self.blue]), from: 10, into: sink, model: model)
        await host(sink, #"{"t":"rb.page","url":"https://old.example.test/b","title":"B","loading":false,"can_go_back":true,"can_go_forward":false}"#)
        for _ in 0..<100 where !Self.near(model.topColor, Self.blue) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(Self.near(model.topColor, Self.blue), "the page at rest's own top, with no frame after (\(Self.hex(model.topColor)))")
    }

    /// An older Mac's reload of the same address (a theme the page picks when it loads) is a load
    /// too: read once more when it ends.
    @Test(.timeLimit(.minutes(1))) func anOlderMacsReloadIsReadAgain() async throws {
        let (model, _, sink) = try await model()
        let log = ColorLog()
        log.watch(model)
        await host(sink, #"{"t":"rb.page","url":"https://old.example.test/","title":"Old","loading":false,"can_go_back":false,"can_go_forward":false}"#)
        try await play(try Self.encode(tops: [Self.white, Self.white]), into: sink, model: model)
        await host(sink, #"{"t":"rb.page","url":"https://old.example.test/","title":"Old","loading":true,"can_go_back":false,"can_go_forward":false}"#)
        try await play(try Self.encode(tops: [Self.header, Self.header]), from: 10, into: sink, model: model)
        await host(sink, #"{"t":"rb.page","url":"https://old.example.test/","title":"Old","loading":false,"can_go_back":false,"can_go_forward":false}"#)
        for _ in 0..<100 where log.values.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(Self.near(model.topColor, Self.header), "the reloaded page's own top (\(Self.hex(model.topColor)))")
        #expect(log.values.count == 2, "once per load: \(log.values)")
    }
}
