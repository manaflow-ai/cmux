import AppKit
import CmuxNextDesign
import CoreText
import QuartzCore

/// Some cells of one line of the terminal, drawn as the page's canvas draws them: `ui-monospace`
/// (SF Mono), each glyph centered in its cell, the line's middle at `lineY`.
final class SplashOpeningGlyphsView: NSView {
    struct PreparedGlyph {
        let line: CTLine
        let x: CGFloat
    }

    let preparedGlyphs: [PreparedGlyph]
    private let baseline: CGFloat

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    init(glyphs: [SplashIntroLeadIn.Glyph], lineY: CGFloat, metrics: SplashOpeningTextMetrics) {
        self.baseline = lineY + metrics.middleToBaseline
        let columns: ClosedRange<Int>
        if let first = glyphs.first {
            var minCol = first.column
            var maxCol = first.column
            for glyph in glyphs.dropFirst() {
                if glyph.column < minCol { minCol = glyph.column }
                if glyph.column > maxCol { maxCol = glyph.column }
            }
            columns = minCol...maxCol
        } else {
            columns = 0...0
        }
        var prepared: [PreparedGlyph] = []
        prepared.reserveCapacity(glyphs.count)
        for glyph in glyphs {
            let color = NSColor(srgbRed: glyph.rgb.red / 255, green: glyph.rgb.green / 255, blue: glyph.rgb.blue / 255, alpha: 1) // colour-allow: approved immersive onboarding studio palette
            let text = NSAttributedString(string: String(glyph.character), attributes: [
                .font: glyph.bold ? metrics.boldFont : metrics.font,
                .foregroundColor: color,
            ])
            let line = CTLineCreateWithAttributedString(text)
            let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            let centerX = SplashOpeningTextMetrics.padLeft + CGFloat(glyph.column) * metrics.charW + metrics.charW * 0.5
            prepared.append(PreparedGlyph(line: line, x: centerX - width * 0.5))
        }
        self.preparedGlyphs = prepared
        super.init(frame: metrics.cellsFrame(columns, lineY: lineY))
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !preparedGlyphs.isEmpty, let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.saveGState()
        // Glyph places count from the terminal's corner, not from this view's.
        ctx.translateBy(x: -frame.minX, y: -frame.minY)
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        let smooth = ProcessFontSmoothing.chrome.smoothsStems
        ctx.setAllowsFontSmoothing(smooth)
        ctx.setShouldSmoothFonts(smooth)
        ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        for glyph in preparedGlyphs {
            ctx.textPosition = CGPoint(x: glyph.x, y: baseline)
            CTLineDraw(glyph.line, ctx)
        }
        ctx.restoreGState()
    }
}

/// The text of the opening terminal and its motion: ``start(at:)`` plays ``SplashIntroLeadIn`` with
/// render-server animations, so a main thread that is busy with the launch does not hold a frame.
final class SplashOpeningWakeView: NSView {
    /// The prompt, the command and the two cursors of the first line: they fade in together.
    private let promptLine = FlippedLayerView()
    private var commandViews: [NSView] = []
    private let typingCursor = NSView()
    private let returnCursor = NSView()
    private var bannerViews: [(view: NSView, printRow: Int)] = []
    /// The prompt under the banner and its cursor.
    private let postLine = FlippedLayerView()
    private let postCursor = NSView()
    private var builtHeight: CGFloat = 0
    private(set) var builtMetrics: SplashOpeningTextMetrics?
    /// Every view the last ``build()`` put in: the next build takes them out.
    private var builtViews: [NSView] = []

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private static let typingCursorColor: CGColor = NSColor(srgbRed: 216.0 / 255.0, green: 222.0 / 255.0, blue: 234.0 / 255.0, alpha: 0.88).cgColor // colour-allow: approved immersive onboarding studio palette
    private static let returnCursorColor: CGColor = NSColor(srgbRed: 216.0 / 255.0, green: 222.0 / 255.0, blue: 234.0 / 255.0, alpha: 0.84).cgColor // colour-allow: approved immersive onboarding studio palette
    private static let easedTiming = CAMediaTimingFunction(controlPoints: 0.25, 0.46, 0.45, 0.94) // motion-allow: approved immersive onboarding choreography (the page's own prompt fade)
    private static let linearTiming = CAMediaTimingFunction(name: .linear) // motion-allow: approved immersive onboarding choreography (the page's own print fade)

    /// Builds the text for this terminal's height. At rest the terminal shows the end of the part: the
    /// command, the banner and the waiting prompt. The animations hold back what the timeline has not reached.
    private func build() -> SplashOpeningTextMetrics {
        if let builtMetrics, builtHeight == bounds.height { return builtMetrics }
        builtHeight = bounds.height
        for view in builtViews { view.removeFromSuperview() }
        let metrics = SplashOpeningTextMetrics(terminalHeight: bounds.height)
        builtMetrics = metrics
        let promptY = SplashOpeningTextMetrics.promptY
        let promptColumns = SplashIntroLeadIn.prompt.count

        promptLine.frame = bounds
        let promptGlyphs = SplashOpeningGlyphsView(
            glyphs: SplashIntroLeadIn.glyphs(SplashIntroLeadIn.prompt, from: 0, rgb: SplashIntroLeadIn.promptRGB),
            lineY: promptY, metrics: metrics)
        promptLine.addSubview(promptGlyphs)
        // One view for each key, so each character shows at its own time.
        commandViews = SplashIntroLeadIn.glyphs(SplashIntroLeadIn.command, from: promptColumns, rgb: SplashIntroLeadIn.commandRGB).map {
            SplashOpeningGlyphsView(glyphs: [$0], lineY: promptY, metrics: metrics)
        }
        commandViews.forEach(promptLine.addSubview)
        // The typing cursor's frame is its place after the last key; it is clear at rest.
        typingCursor.wantsLayer = true
        typingCursor.layer?.backgroundColor = Self.typingCursorColor
        typingCursor.alphaValue = 0
        typingCursor.frame = metrics.cursorFrame(column: promptColumns + SplashIntroLeadIn.command.count, lineY: promptY)
        promptLine.addSubview(typingCursor)
        // After Return the cursor drops to the next line's start until the banner prints.
        returnCursor.wantsLayer = true
        returnCursor.layer?.backgroundColor = Self.returnCursorColor
        returnCursor.alphaValue = 0
        returnCursor.frame = metrics.cursorFrame(column: 0, lineY: promptY + metrics.lineH)
        promptLine.addSubview(returnCursor)
        addSubview(promptLine)

        bannerViews = SplashIntroLeadIn.bannerRows(shortcutCount: metrics.shortcutCount).map { row in
            let view = SplashOpeningGlyphsView(glyphs: row.glyphs, lineY: metrics.bannerTopY + row.line * metrics.lineH, metrics: metrics)
            addSubview(view)
            return (view, row.printRow)
        }

        postLine.frame = bounds
        postLine.isHidden = !metrics.hasPostPromptRoom
        let postGlyphs = SplashOpeningGlyphsView(
            glyphs: SplashIntroLeadIn.glyphs(SplashIntroLeadIn.prompt, from: 0, rgb: SplashIntroLeadIn.promptRGB),
            lineY: metrics.postPromptY, metrics: metrics)
        postLine.addSubview(postGlyphs)
        postCursor.wantsLayer = true
        postCursor.layer?.backgroundColor = Self.typingCursorColor
        postCursor.frame = metrics.cursorFrame(column: promptColumns, lineY: metrics.postPromptY)
        postLine.addSubview(postCursor)
        addSubview(postLine)
        builtViews = [promptGlyphs, typingCursor, returnCursor, promptLine, postGlyphs, postCursor, postLine] + commandViews + bannerViews.map(\.view)
        return metrics
    }

    /// Plays the intro's first part from `beginTime` (`CACurrentMediaTime` clock).
    func start(at beginTime: CFTimeInterval) {
        stop()
        let metrics = build()
        isHidden = false
        let keyTimes = SplashIntroLeadIn.keyTimesMs
        let returnMs = SplashIntroLeadIn.returnAtMs
        let printMs = SplashIntroLeadIn.printStartMs
        let promptColumns = SplashIntroLeadIn.prompt.count

        /// `layer` is clear until `fromMs`, then fades in over `fadeMs`.
        func fadeIn(_ layer: CALayer?, fromMs: Double, fadeMs: Double, eased: Bool = false) {
            guard let layer else { return }
            let fade = CABasicAnimation(keyPath: "opacity") // motion-allow: approved immersive onboarding choreography (the page's own intro, played by the render server)
            fade.fromValue = 0.0
            fade.toValue = 1.0
            fade.duration = fadeMs / 1000
            fade.timingFunction = eased ? Self.easedTiming : Self.linearTiming
            fade.beginTime = layer.convertTime(beginTime + fromMs / 1000, from: nil)
            fade.fillMode = .backwards
            layer.add(fade, forKey: Self.animationKey)
        }
        /// `layer` takes `values` by turns: the first until `flipsMs[0]`, and so on; after `endMs` its own value.
        func steps(_ layer: CALayer?, keyPath: String, values: [CGFloat], flipsMs: [Double], endMs: Double, key: String = SplashOpeningWakeView.animationKey) {
            guard let layer else { return }
            let step = CAKeyframeAnimation(keyPath: keyPath) // motion-allow: approved immersive onboarding choreography (the page's own intro, played by the render server)
            step.values = values
            step.keyTimes = ([0] + flipsMs + [endMs]).map { NSNumber(value: $0 / endMs) }
            step.calculationMode = .discrete
            step.duration = endMs / 1000
            step.beginTime = layer.convertTime(beginTime, from: nil)
            step.fillMode = .backwards
            layer.add(step, forKey: key)
        }

        /// `layer` is clear until `untilMs`, then shows.
        func hold(_ layer: CALayer?, untilMs: Double) {
            guard let layer else { return }
            let hold = CABasicAnimation(keyPath: "opacity") // motion-allow: approved immersive onboarding choreography (the page's own typing, played by the render server)
            hold.fromValue = 0.0
            hold.toValue = 0.0
            hold.duration = untilMs / 1000
            hold.beginTime = layer.convertTime(beginTime, from: nil)
            hold.fillMode = .backwards
            layer.add(hold, forKey: Self.animationKey)
        }

        fadeIn(promptLine.layer, fromMs: 0, fadeMs: SplashIntroLeadIn.promptFadeMs, eased: true)
        // The typing cursor: lit and dark by turns until the typing starts, lit while it types, gone at Return.
        steps(typingCursor.layer, keyPath: "opacity", values: [1, 0, 1, 0, 1],
              flipsMs: SplashIntroLeadIn.cursorFlipsMs + [SplashIntroLeadIn.typeStartMs], endMs: returnMs)
        // It steps one cell with each key.
        let restX = metrics.cursorX(column: promptColumns + keyTimes.count)
        steps(typingCursor.layer, keyPath: "transform.translation.x",
              values: (0...keyTimes.count).map { metrics.cursorX(column: promptColumns + $0) - restX },
              flipsMs: keyTimes, endMs: returnMs, key: Self.stepKey)
        // Each character of the command stays clear until its key (a space has a key, and no view).
        let glyphKeyTimes = zip(SplashIntroLeadIn.command, keyTimes).compactMap { $0.0 == " " ? nil : $0.1 }
        for (view, keyMs) in zip(commandViews, glyphKeyTimes) {
            hold(view.layer, untilMs: keyMs)
        }
        steps(returnCursor.layer, keyPath: "opacity", values: [0, 1], flipsMs: [returnMs], endMs: printMs)
        for (view, printRow) in bannerViews {
            fadeIn(view.layer, fromMs: printMs + Double(printRow) * SplashIntroLeadIn.printRowStaggerMs,
                   fadeMs: SplashIntroLeadIn.printRowFadeMs)
        }
        fadeIn(postLine.layer, fromMs: SplashIntroLeadIn.postPromptAtMs, fadeMs: SplashIntroLeadIn.postPromptFadeMs)
        if let cursorLayer = postCursor.layer {
            let blink = CAKeyframeAnimation(keyPath: "opacity") // motion-allow: approved immersive onboarding choreography (the page's own waiting cursor)
            blink.values = [1.0, 0.0]
            blink.keyTimes = [0, 0.5, 1]
            blink.calculationMode = .discrete
            blink.duration = SplashIntroLeadIn.postCursorTurnMs * 2 / 1000
            blink.repeatCount = .infinity
            blink.beginTime = cursorLayer.convertTime(beginTime + SplashIntroLeadIn.postPromptAtMs / 1000, from: nil)
            blink.fillMode = .backwards
            cursorLayer.add(blink, forKey: Self.animationKey)
        }
    }

    /// Ends ``start(at:)``: the page draws the terminal's text from here.
    func stop() {
        isHidden = true
        promptLine.layer?.removeAnimation(forKey: Self.animationKey)
        typingCursor.layer?.removeAnimation(forKey: Self.animationKey)
        typingCursor.layer?.removeAnimation(forKey: Self.stepKey)
        returnCursor.layer?.removeAnimation(forKey: Self.animationKey)
        postLine.layer?.removeAnimation(forKey: Self.animationKey)
        postCursor.layer?.removeAnimation(forKey: Self.animationKey)
        for view in commandViews { view.layer?.removeAnimation(forKey: Self.animationKey) }
        for entry in bannerViews { entry.view.layer?.removeAnimation(forKey: Self.animationKey) }
    }

    private static let animationKey = "splashWake"
    private static let stepKey = "splashWakeStep"
}

private final class FlippedLayerView: NSView {
    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}
