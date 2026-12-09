#if DEBUG && os(iOS)
import CmuxMobileTransport
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import os
import VideoToolbox

/// Synthetic host messages for the real browser model and its production controls.
/// This transport never opens a network connection or reads account data.
final class BrowserEventsDemoTransport: BrowserStreamOpening, Sendable {
    let scene: String

    init(scene: String) { self.scene = scene }

    func openBrowser(tab: String, url: String?, sink: any BrowserStreamSink) async throws -> any BrowserStreamConnection {
        BrowserEventsDemoConnection(sink: sink, scene: scene)
    }

    /// A Mac phone tab's simulator (`ws-edge-simulator`): the same synthetic stream.
    func openSurface(tab: String, sink: any BrowserStreamSink) async throws -> any BrowserStreamConnection {
        BrowserEventsDemoConnection(sink: sink, scene: scene)
    }
}

private final class BrowserEventsDemoConnection: BrowserStreamConnection, Sendable {
    private struct State {
        var closed = false
        var task: Task<Void, Never>?
        /// `resize`: the picture size (pixels) the synthetic Mac renders now, after the
        /// latency of a real Mac's resize.
        var pixels: (width: Int, height: Int)?
        /// Size answers and the focus cycle in flight, cancelled by close.
        var jobs: [Task<Void, Never>] = []
    }

    /// `resize`: how long the synthetic Mac takes to answer a new page size (a real Mac's
    /// page lays out again and its capture restarts: about a quarter second).
    static let resizeLatency: Duration = .milliseconds(400)

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let sink: any BrowserStreamSink
    private let scene: String

    init(sink: any BrowserStreamSink, scene: String) {
        self.sink = sink
        self.scene = scene
        // One bounded fixture sequence, cancelled by close. Give the model time to
        // attach the returned connection before the synthetic host welcomes it.
        let task = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(300))
                self?.emit(#"{"t":"welcome","caps":[]}"#)
                self?.emit(#"{"t":"rb.screen_applied"}"#)
                try await Task.sleep(for: .milliseconds(500))
                self?.showInitialEvent()
                if self?.scene == "keyboard" {
                    let focus = Task<Void, Never> { [weak self] in await self?.cycleFocus() }
                    self?.state.withLock { $0.jobs.append(focus) }
                }
                // `video`: a page that never stops moving (a match clip), for the
                // tab grid's frozen frame (verify: BrowserTabFreezeUITests).
                if self?.scene == "video" { await self?.playVideo() }
                // `page-bg-*`: a news page scrolling under its hero and sticky header, its
                // background said in `rb.page` (verify: StreamPageBackgroundUITests).
                if self?.scene.hasPrefix("page-bg-") == true { await self?.playScrollingPage() }
                // `resize`: a page that renders at whatever size the phone asks for, a beat
                // late as a Mac does (verify: BrowserKeyboardResizeUITests).
                if self?.rendersPage == true { await self?.playPage() }
            } catch { return }
        }
        state.withLock { $0.task = task }
    }

    /// `resize` and `keyboard`: the synthetic Mac renders a page at the phone's size.
    /// `under-light`, `under-dark` and `under-error` too, but only at the first size: the page
    /// keeps that picture when the keyboard rises, so a light, a dark or an error page (dark,
    /// with white capsule buttons, as the localhost error page Aziz saw it under on 12-04) runs
    /// under the key bar (a Mac slow to answer; the key bar's edges are judged over it,
    /// BrowserKeyRowFadeUITests).
    private var rendersPage: Bool { ["resize", "keyboard", "under-light", "under-dark", "under-error"].contains(scene) }
    private var keepsFirstSize: Bool { scene.hasPrefix("under-") }
    /// The synthetic page's look.
    private var look: DemoVideoEncoder.Look {
        switch scene {
        case "under-dark": .dark
        case "under-error": .error
        default: .light
        }
    }

    /// `keyboard` (the What's New clip): the page focuses a field, so the keyboard rises, and
    /// blurs it 3 s later, so it goes; a few times, cancelled with the connection.
    private func cycleFocus() async {
        for _ in 0..<6 {
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            emit(#"{"t":"rb.text_input","input_type":"text"}"#)
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            emit(#"{"t":"rb.text_input","input_type":"none"}"#)
        }
    }

    private func emit(_ json: String) {
        guard !state.withLock({ $0.closed }) else { return }
        sink.browserMessage(Data(json.utf8))
    }

    private func showInitialEvent() {
        switch scene {
        case "select":
            emit(#"""
            {"t":"rb.menu.show","token":2,"menu":{"kind":"select","selected":2,"multiple":false,"items":[
              {"id":0,"type":"group","label":"Teams & projects"},
              {"id":1,"type":"option","label":"Design"},
              {"id":2,"type":"option","label":"R&D"},
              {"id":3,"type":"option","label":"Engineering"},
              {"id":4,"type":"option","label":"Archived","enabled":false}]}}
            """#)
        case "dialog", "confirm":
            emit(#"{"t":"rb.dialog.show","token":3,"dialog":{"kind":"confirm","origin":"https://events.example.test","message":"Save changes to this project?"}}"#)
        case "resize", "keyboard", "under-light", "under-dark", "under-error":
            // The page has history: the toolbar's ‹ › dock shows beside the Keyboard button.
            emit(#"{"t":"rb.page","url":"https://events.example.test/form","title":"Project form","loading":false,"can_go_back":true,"can_go_forward":true}"#)
        case "loopback":
            // A Mac dev server's page that was navigated to (BrowserPlacementDemoRoot `loopback`): it has history.
            emit(#"{"t":"rb.page","url":"http://127.0.0.1:8791/","title":"127.0.0.1","loading":false,"can_go_back":true,"can_go_forward":false}"#)
        case "prompt":
            emit(#"{"t":"rb.dialog.show","token":3,"dialog":{"kind":"prompt","origin":"https://events.example.test","message":"Name this project","default_text":"Research notes"}}"#)
        case "page-bg-light", "page-bg-theme":
            emit(Self.newsPage(background: "\"#ffffff\""))
        case "page-bg-dark":
            emit(Self.newsPage(background: "\"#0f1115\""))
        case "page-bg-legacy":
            // A Mac from before `background`: its `rb.page` has no such key.
            emit(Self.newsPage(background: nil))
        case "video":
            // A page that loaded, from a Mac from before `background`: the phone reads its first
            // picture's top once for the color around it (verify: TopScrollEdgeUITests).
            emit(#"{"t":"rb.page","url":"https://video.example.test/","title":"Match","loading":false,"can_go_back":false,"can_go_forward":false}"#)
        default: break
        }
    }

    /// The news page's `rb.page`; `background` is the JSON value of its key (nil: no key).
    static func newsPage(background: String?) -> String {
        let key = background.map { #","background":\#($0)"# } ?? ""
        return #"{"t":"rb.page","url":"https://news.example.test/","title":"Example News","loading":false,"can_go_back":false,"can_go_forward":false\#(key)}"#
    }

    /// `page-bg-theme`: the page switches to its dark theme this long after it opens.
    static let themeSwitchAfter: Duration = .seconds(6)

    /// `page-bg-*`: 30 fps of a news page scrolling by itself, as a person scrolls a real one: a
    /// hero image across the top (so the top row's color changes every frame), then a sticky dark
    /// header once the hero has scrolled past, over a white body (`page-bg-dark`: a dark body). The
    /// page's background, in `rb.page`, never changes; `page-bg-theme` switches the body and the
    /// background to the dark theme after `themeSwitchAfter`, as a page's own theme toggle does.
    private func playScrollingPage() async {
        // width-allow: the synthetic H.264 picture's pixel size; the page draws it aspect-fit to its own bounds
        guard let encoder = DemoVideoEncoder(width: 390, height: 760, scrolling: true) else { return }
        encoder.darkBody = scene == "page-bg-dark"
        let started = ContinuousClock.now
        var frame: UInt32 = 0
        while !Task.isCancelled, !state.withLock({ $0.closed }) {
            if scene == "page-bg-theme", !encoder.darkBody, started.duration(to: .now) >= Self.themeSwitchAfter {
                encoder.darkBody = true
                emit(Self.newsPage(background: "\"#0f1115\""))
            }
            let now = DispatchTime.now().uptimeNanoseconds / 1_000
            let keyframe = frame % 60 == 0
            for unit in encoder.encode(frame: Int(frame), keyframe: keyframe) {
                sink.browserFrame(BrowserStreamFrame(stream: 0, frame: frame, keyframe: keyframe, accessUnit: unit,
                                                     captureMicros: now, receivedMicros: now, ageMicros: 0))
            }
            frame &+= 1
            // The page's frame rate (a bounded fixture pace, cancelled with the connection).
            do { try await Task.sleep(for: .milliseconds(33)) } catch { return }
        }
    }

    /// 30 fps of real H.264, framed as the Mac sends it, until closed: a bar
    /// sweeping across a background whose hue turns, so any two frames differ.
    private func playVideo() async {
        // width-allow: the synthetic H.264 picture's pixel size; the page draws it aspect-fit to its own bounds
        guard let encoder = DemoVideoEncoder(width: 390, height: 760) else { return }
        var frame: UInt32 = 0
        while !Task.isCancelled, !state.withLock({ $0.closed }) {
            let now = DispatchTime.now().uptimeNanoseconds / 1_000
            let keyframe = frame % 60 == 0
            for unit in encoder.encode(frame: Int(frame), keyframe: keyframe) {
                sink.browserFrame(BrowserStreamFrame(stream: 0, frame: frame, keyframe: keyframe, accessUnit: unit,
                                                     captureMicros: now, receivedMicros: now, ageMicros: 0))
            }
            frame &+= 1
            // The demo clip's frame rate (a bounded fixture pace, cancelled with the connection).
            do { try await Task.sleep(for: .milliseconds(33)) } catch { return }
        }
    }

    /// `resize` answers the phone's page size (`rb.open`, `rb.screen`) as a Mac does: after
    /// `resizeLatency`, its pictures come at that size.
    func send(message: Data) throws {
        guard rendersPage,
              let json = try JSONSerialization.jsonObject(with: message) as? [String: Any],
              ["rb.open", "rb.screen"].contains(json["t"] as? String ?? ""),
              let screen = json["screen"] as? [String: Any],
              let cssWidth = (screen["css_width"] as? NSNumber)?.doubleValue,
              let cssHeight = (screen["css_height"] as? NSNumber)?.doubleValue else { return }
        let scale = (screen["scale"] as? NSNumber)?.doubleValue ?? 2
        // Even pixel sizes, as an H.264 encoder takes them.
        func even(_ css: Double) -> Int { min(max(Int(css * scale / 2), 32), 4096) * 2 }
        let pixels = (width: even(cssWidth), height: even(cssHeight))
        let keepsFirst = keepsFirstSize
        // One bounded wait per size request, cancelled by close.
        let task = Task<Void, Never> { [weak self] in
            do { try await Task.sleep(for: Self.resizeLatency) } catch { return }
            self?.state.withLock { state in
                if !keepsFirst || state.pixels == nil { state.pixels = pixels }
            }
        }
        state.withLock { $0.jobs.append(task) }
    }

    /// `resize`: 30 fps of a synthetic web page at the size the phone last asked for.
    private func playPage() async {
        var encoder: DemoVideoEncoder?
        var frame: UInt32 = 0
        while !Task.isCancelled, !state.withLock({ $0.closed }) {
            if let pixels = state.withLock({ $0.pixels }) {
                var keyframe = frame % 60 == 0
                if encoder.map({ $0.size != pixels }) ?? true {
                    encoder = DemoVideoEncoder(width: pixels.width, height: pixels.height, page: true, look: look)
                    keyframe = true
                }
                let now = DispatchTime.now().uptimeNanoseconds / 1_000
                for unit in encoder?.encode(frame: Int(frame), keyframe: keyframe) ?? [] {
                    sink.browserFrame(BrowserStreamFrame(stream: 0, frame: frame, keyframe: keyframe, accessUnit: unit,
                                                         captureMicros: now, receivedMicros: now, ageMicros: 0))
                }
                frame &+= 1
            }
            // The page's frame rate (a bounded fixture pace, cancelled with the connection).
            do { try await Task.sleep(for: .milliseconds(33)) } catch { return }
        }
    }

    func send(input: Data, mustDeliver: Bool) throws {
        guard scene == "context",
              let event = try JSONSerialization.jsonObject(with: input) as? [String: Any],
              event["e"] as? String == "pointer", event["kind"] as? String == "up",
              (event["button"] as? NSNumber)?.intValue == 2 else { return }
        // Answer the actual StreamView long-press request, so UIKit presents the
        // production menu through the same deferred callback as a linked Mac.
        emit(#"""
        {"t":"rb.menu.show","token":1,"menu":{"kind":"context","items":[
          {"id":33000,"type":"command","label":"&Back","enabled":true},
          {"id":33001,"type":"command","label":"&Forward","enabled":false},
          {"id":33002,"type":"command","label":"&Reload","enabled":true}]}}
        """#)
    }

    func requestKeyframe() {}
    func noteDecode(micros: UInt32) {}
    func stats() -> BrowserStreamStats { BrowserStreamStats() }
    func nowMicros() -> UInt64 { DispatchTime.now().uptimeNanoseconds / 1_000 }
    func setVisible(_ visible: Bool) {}

    func close() {
        let tasks = state.withLock { value in
            value.closed = true
            let tasks = [value.task].compactMap { $0 } + value.jobs
            value.task = nil
            value.jobs = []
            return tasks
        }
        for task in tasks { task.cancel() }
    }
}

/// A synthetic clip encoded with VideoToolbox (the demo's stand-in for the
/// Mac's page capture). Each call draws one picture and returns its Annex-B
/// access units, parameter sets before a keyframe.
private final class DemoVideoEncoder {
    private let session: VTCompressionSession
    private let width: Int
    private let height: Int
    /// A synthetic web page (`resize`) instead of the moving clip.
    private let page: Bool
    /// The synthetic page's colors.
    enum Look { case light, dark, error }
    private let look: Look
    /// The scrolling news page (`page-bg-*`) instead of the moving clip.
    private let scrolling: Bool
    /// The scrolling page's dark theme (its body `#0f1115`, not white).
    var darkBody = false
    var size: (width: Int, height: Int) { (width, height) }

    init?(width: Int, height: Int, page: Bool = false, look: Look = .light, scrolling: Bool = false) {
        var created: VTCompressionSession?
        let status = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
                                                codecType: kCMVideoCodecType_H264, encoderSpecification: nil,
                                                imageBufferAttributes: nil, compressedDataAllocator: nil,
                                                outputCallback: nil, refcon: nil, compressionSessionOut: &created)
        guard status == noErr, let created else { return nil }
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        session = created
        self.width = width
        self.height = height
        self.page = page
        self.look = look
        self.scrolling = scrolling
    }

    deinit { VTCompressionSessionInvalidate(session) }

    func encode(frame: Int, keyframe: Bool) -> [Data] {
        var pixels: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &pixels)
        guard let buffer = pixels else { return [] }
        draw(frame: frame, into: buffer)
        let units = OSAllocatedUnfairLock(initialState: [Data]())
        let properties: CFDictionary? = keyframe ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        VTCompressionSessionEncodeFrame(session, imageBuffer: buffer, presentationTimeStamp: CMTime(value: Int64(frame), timescale: 30),
                                        duration: .invalid, frameProperties: properties, infoFlagsOut: nil) { _, _, sample in
            guard let sample else { return }
            let unit = Self.annexB(sample)
            units.withLock { $0.append(unit) }
        }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        return units.withLock { $0 }
    }

    private func draw(frame: Int, into buffer: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return }
        if page { return drawPage(frame: frame, in: context) }
        if scrolling { return drawScrollingPage(frame: frame, in: context) }
        let hue = CGFloat(frame % 180) / 180
        context.setFillColor(Self.color(hue: hue, brightness: 0.55))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        // A pitch-like stripe pattern and a bar sweeping across it.
        context.setFillColor(Self.color(hue: hue, brightness: 0.45))
        for row in stride(from: 0, to: height, by: 80) { context.fill(CGRect(x: 0, y: row, width: width, height: 40)) }
        let x = CGFloat(frame * 9 % (width + 120)) - 60
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: x, y: 0, width: 60, height: CGFloat(height)))
        context.fillEllipse(in: CGRect(x: CGFloat(width) - x - 40, y: CGFloat(height) / 2 - 40, width: 80, height: 80))
    }

    /// A light web page drawn at 2 pixels per CSS pixel, its layout fixed in CSS pixels from
    /// the top (so a shorter page only ends sooner): a header band, rows of text, and the
    /// markers a UI test measures: magenta bars 2 CSS px wide down both side edges (the
    /// picture's width on screen) and a green band 4 CSS px tall at its bottom edge (its
    /// height). A small square steps along the header so every frame differs.
    private func drawPage(frame: Int, in context: CGContext) {
        let w = CGFloat(width), h = CGFloat(height), px: CGFloat = 2
        // CoreGraphics' origin is the bottom left: `top(y)` is y pixels from the top.
        func top(_ y: CGFloat, _ height: CGFloat) -> CGFloat { h - y - height }
        let dark = look != .light
        context.setFillColor(look == .error ? CGColor(gray: 0, alpha: 1)
                             : dark ? CGColor(red: 0.11, green: 0.12, blue: 0.16, alpha: 1)
                             : CGColor(red: 0.97, green: 0.97, blue: 0.98, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: w, height: h))
        context.setFillColor(CGColor(red: 0.09, green: 0.18, blue: 0.36, alpha: 1))
        context.fill(CGRect(x: 0, y: top(0, 56 * px), width: w, height: 56 * px))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 16 * px + CGFloat(frame % 40) * px, y: top(20 * px, 16 * px), width: 16 * px, height: 16 * px))
        context.setFillColor(CGColor(gray: dark ? 0.42 : 0.62, alpha: 1))
        var y: CGFloat = 80 * px
        var row = 0
        while y + 12 * px < h {
            if look == .error {
                // The error page's white capsule buttons ("Mirror from Mac"), down the page.
                context.setFillColor(CGColor(gray: 0.95, alpha: 1))
                context.addPath(CGPath(roundedRect: CGRect(x: 24 * px, y: top(y, 48 * px), width: w - 48 * px, height: 48 * px),
                                       cornerWidth: 24 * px, cornerHeight: 24 * px, transform: nil))
                context.fillPath()
                y += 96 * px
                continue
            }
            let length = [0.86, 0.72, 0.9, 0.55][row % 4]
            context.fill(CGRect(x: 16 * px, y: top(y, 12 * px), width: (w - 32 * px) * length, height: 12 * px))
            y += 28 * px
            row += 1
        }
        context.setFillColor(CGColor(red: 1, green: 0, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 2 * px, height: h))
        context.fill(CGRect(x: w - 2 * px, y: 0, width: 2 * px, height: h))
        context.setFillColor(CGColor(red: 0, green: 0.8, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: w, height: 4 * px))
    }

    /// The news page at its scroll offset for `frame`, one pixel per CSS pixel: a hero image (bands
    /// whose hue turns down the page) 320 px tall, then the article (rows of text and a card) on the
    /// body's color; a dark header 56 px tall sticks to the top once the hero has scrolled past it.
    /// The offset runs 0 to 900 and starts again, so the top row cycles through the hero's colors,
    /// then the header's.
    private func drawScrollingPage(frame: Int, in context: CGContext) {
        let w = CGFloat(width), h = CGFloat(height)
        func top(_ y: CGFloat, _ height: CGFloat) -> CGFloat { h - y - height }
        let offset = CGFloat(frame * 5 % 900)
        let body = darkBody ? CGColor(red: 15 / 255, green: 17 / 255, blue: 21 / 255, alpha: 1) : CGColor(gray: 1, alpha: 1)
        context.setFillColor(body)
        context.fill(CGRect(x: 0, y: 0, width: w, height: h))
        // The hero: 40 bands of 8 px, their hue turning down the image.
        let hero: CGFloat = 320
        for band in 0..<40 {
            let y = CGFloat(band) * 8 - offset
            guard y + 8 > 0, y < h else { continue }
            context.setFillColor(Self.color(hue: CGFloat(band) / 40, brightness: 0.75))
            context.fill(CGRect(x: 0, y: top(y, 8), width: w, height: 8))
        }
        // The article: a headline, rows of text, a card.
        context.setFillColor(darkBody ? CGColor(gray: 0.85, alpha: 1) : CGColor(gray: 0.1, alpha: 1))
        let headline = hero + 24 - offset
        context.fill(CGRect(x: 16, y: top(headline, 22), width: w * 0.8, height: 22))
        context.setFillColor(darkBody ? CGColor(gray: 0.35, alpha: 1) : CGColor(gray: 0.72, alpha: 1))
        var y = hero + 70 - offset
        var row = 0
        while y < h {
            if y + 12 > 0 {
                if row % 9 == 8 {
                    context.setFillColor(darkBody ? CGColor(gray: 0.16, alpha: 1) : CGColor(gray: 0.93, alpha: 1))
                    context.fill(CGRect(x: 16, y: top(y, 90), width: w - 32, height: 90))
                    context.setFillColor(darkBody ? CGColor(gray: 0.35, alpha: 1) : CGColor(gray: 0.72, alpha: 1))
                    y += 110
                    row += 1
                    continue
                }
                let length = [0.9, 0.76, 0.84, 0.6][row % 4]
                context.fill(CGRect(x: 16, y: top(y, 10), width: (w - 32) * length, height: 10))
            }
            y += 24
            row += 1
        }
        // The sticky header, once the hero has scrolled past it.
        if offset >= hero - 56 {
            context.setFillColor(CGColor(red: 0x1c / 255, green: 0x23 / 255, blue: 0x33 / 255, alpha: 1))
            context.fill(CGRect(x: 0, y: top(0, 56), width: w, height: 56))
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(CGRect(x: 16, y: top(20, 16), width: 96, height: 16))
        }
    }

    private static func color(hue: CGFloat, brightness: CGFloat) -> CGColor {
        // HSB to RGB, saturation 0.6.
        let h = hue * 6, s: CGFloat = 0.6, v = brightness
        let i = Int(h) % 6, f = h - CGFloat(Int(h))
        let p = v * (1 - s), q = v * (1 - s * f), t = v * (1 - s * (1 - f))
        let (r, g, b): (CGFloat, CGFloat, CGFloat) = switch i {
        case 0: (v, t, p)
        case 1: (q, v, p)
        case 2: (p, v, t)
        case 3: (p, q, v)
        case 4: (t, p, v)
        default: (v, p, q)
        }
        return CGColor(red: r, green: g, blue: b, alpha: 1)
    }

    /// AVCC sample to Annex-B, with the parameter sets in front of a keyframe.
    private static func annexB(_ sample: CMSampleBuffer) -> Data {
        var out = Data()
        let start: [UInt8] = [0, 0, 0, 1]
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        let keyframe = !(attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
        if keyframe, let format = CMSampleBufferGetFormatDescription(sample) {
            var count = 0
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: 0, parameterSetPointerOut: nil,
                                                               parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
            for index in 0..<count {
                var pointer: UnsafePointer<UInt8>?
                var size = 0
                CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: index, parameterSetPointerOut: &pointer,
                                                                   parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                if let pointer { out.append(contentsOf: start); out.append(pointer, count: size) }
            }
        }
        guard let block = CMSampleBufferGetDataBuffer(sample) else { return out }
        var length = 0
        var pointer: UnsafeMutablePointer<CChar>?
        CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &pointer)
        guard let pointer else { return out }
        let bytes = UnsafeRawPointer(pointer).assumingMemoryBound(to: UInt8.self)
        var offset = 0
        while offset + 4 <= length {
            let nal = Int(bytes[offset]) << 24 | Int(bytes[offset + 1]) << 16 | Int(bytes[offset + 2]) << 8 | Int(bytes[offset + 3])
            out.append(contentsOf: start)
            out.append(bytes + offset + 4, count: nal)
            offset += 4 + nal
        }
        return out
    }
}
#endif
