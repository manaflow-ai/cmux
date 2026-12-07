import AppKit
@testable import CmuxHomeCore
import CmuxHomeRender
import Foundation
import Testing
@testable import MessagesLabHome

@MainActor @Suite(.serialized) struct ComposerBlankingProbeTests {
    static let dark = HomePalette.iMessageStyled(
        .init(background: .gray255(24), foreground: .gray255(240), accent: .rgb255(2, 132, 254), failure: .rgb255(255, 69, 58))
    )
    static let longWord = String(repeating: "abcdefghijklmnopqrstuvwxyz", count: 14)
    static let sentence = "there should also be a button to connect github via an app as well here and we should have the setup available here and if the github app is installed we are also able to do more things with it"

    private func renderLayer(_ layer: CALayer, size: CGSize, scale: CGFloat) -> CGImage? {
        let w = max(1, Int((size.width * scale).rounded(.up)))
        let h = max(1, Int((size.height * scale).rounded(.up)))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.scaleBy(x: scale, y: scale)
        if !layer.isGeometryFlipped {
            ctx.translateBy(x: 0, y: size.height)
            ctx.scaleBy(x: 1, y: -1)
        }
        layer.render(in: ctx)
        return ctx.makeImage()
    }

    private func renderCacheDisplay(_ view: NSView) -> NSBitmapImageRep? {
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep
    }

    /// Max luminance (0...255) in `rect` (view points, top-left origin) of an sRGB CGImage rendered at `scale`.
    private func maxLuma(in img: CGImage, rect: CGRect, scale: CGFloat, viewHeight: CGFloat, flipY: Bool) -> UInt8 {
        guard let data = img.dataProvider?.data, let ptr = CFDataGetBytePtr(data) else { return 0 }
        let bpr = img.bytesPerRow
        let bpp = max(4, img.bitsPerPixel / 8)
        let iw = img.width, ih = img.height
        let x0 = max(0, Int(floor(rect.minX * scale)))
        let x1 = min(iw - 1, Int(ceil(rect.maxX * scale)))
        let ry0 = flipY ? (viewHeight - rect.maxY) : rect.minY
        let ry1 = flipY ? (viewHeight - rect.minY) : rect.maxY
        let y0 = max(0, Int(floor(ry0 * scale)))
        let y1 = min(ih - 1, Int(ceil(ry1 * scale)))
        guard x0 <= x1, y0 <= y1 else { return 0 }
        var best: UInt8 = 0
        for y in y0...y1 {
            let row = y * bpr
            for x in x0...x1 {
                let off = row + x * bpp
                let m = max(ptr[off], max(ptr[off + 1], ptr[off + 2]))
                if m > best { best = m }
            }
        }
        return best
    }

    private func maxLuma(in rep: NSBitmapImageRep, rect: CGRect, viewSize: CGSize) -> UInt8 {
        guard let cg = rep.cgImage else { return 0 }
        let scaleX = CGFloat(cg.width) / max(1, viewSize.width)
        return maxLuma(in: cg, rect: rect, scale: scaleX, viewHeight: viewSize.height, flipY: false)
    }

    private func layerSummary(_ l: CALayer?, depth: Int = 0) -> String {
        guard let l else { return "nil" }
        let pad = String(repeating: "  ", count: depth)
        var s = "\(pad)\(type(of: l)) frame=\(l.frame) bounds=\(l.bounds) scale=\(l.contentsScale) grav=\(l.contentsGravity.rawValue) mask=\(l.masksToBounds) hidden=\(l.isHidden) op=\(l.opacity)"
        if let c = l.contents {
            let cf = c as AnyObject
            if CFGetTypeID(cf) == CGImage.typeID {
                let cg = cf as! CGImage
                s += " cgImage=\(cg.width)x\(cg.height)"
            } else {
                s += " contents=\(type(of: cf))"
            }
        }
        if let subs = l.sublayers, !subs.isEmpty, depth < 3 {
            for sub in subs.prefix(8) {
                s += "\n" + layerSummary(sub, depth: depth + 1)
            }
            if subs.count > 8 { s += "\n\(pad)  ...(\(subs.count) sublayers)" }
        }
        return s
    }

    private func viewSummary(_ v: NSView, depth: Int = 0) -> String {
        let pad = String(repeating: "  ", count: depth)
        var s = "\(pad)\(type(of: v)) frame=\(v.frame) bounds=\(v.bounds) hidden=\(v.isHidden) alpha=\(v.alphaValue) layer=\(v.layer.map { "\(type(of: $0)) scale=\($0.contentsScale)" } ?? "nil")"
        if depth < 3 {
            for sub in v.subviews.prefix(10) {
                s += "\n" + viewSummary(sub, depth: depth + 1)
            }
        }
        return s
    }

    @Test func probePixelsGeometryLayersAndFailures() async throws {
        _ = NSApplication.shared
        var lines: [String] = []
        lines.append("OS: \(ProcessInfo.processInfo.operatingSystemVersionString)")
        lines.append("Screens: \(NSScreen.screens.map { "\($0.frame) @ \($0.backingScaleFactor)x" })")

        // 1. Pixel + geometry + layer probe across widths & zooms
        let cases: [(CGFloat, CGFloat, String, String, Bool)] = [
            (700, 1.0, "long-700-1.0", Self.longWord, false),
            (1100, 0.9, "long-1100-0.9", Self.longWord, false),
            (1512, 0.9, "long-1512-0.9", Self.longWord, false),
            (2300, 0.9, "long-2300-0.9", Self.longWord, false),
            (1100, 0.9, "sent-1100-0.9-keydown", Self.sentence, true),
            (1100, 0.85, "long-1100-0.85", Self.longWord, false),
            (1100, 1.5, "long-1100-1.5", Self.longWord, false),
        ]

        for (width, zoom, label, text, useKeyDown) in cases {
            let rig = try await HomeChatRig(history: 0, width: width, height: 900)
            defer { rig.stop() }
            rig.view.applyTheme(active: Self.dark)
            if zoom != 1 { rig.view.zoom = zoom }
            rig.window.orderFront(nil)
            rig.window.makeKey()
            rig.frame()
            let compose = try #require(rig.view.controller.demo?.compose)
            let tv = compose.textView
            let field = tv.view
            _ = rig.window.makeFirstResponder(field)
            rig.window.displayIfNeeded()
            rig.frame()

            if label == "long-1100-0.9" {
                lines.append("--- TREE at \(label) (backing=\(rig.window.backingScaleFactor)) ---")
                lines.append("inlinePredictionType=\(field.inlinePredictionType.rawValue) placement=\(field.layerContentsPlacement.rawValue) redraw=\(field.layerContentsRedrawPolicy.rawValue) copiesOnScroll=\(tv.scrollView.contentView.copiesOnScroll)")
                lines.append(viewSummary(tv.clip))
                lines.append("field.layer:\n" + layerSummary(field.layer))
                lines.append("scrollView.contentView.layer:\n" + layerSummary(tv.scrollView.contentView.layer))
            }

            let typesetsBefore = compose.heightTypesets
            let placesBefore = compose.textView.fullPlaces
            var missingGlyphReports: [String] = []
            var heightMismatchReports: [String] = []
            var originXReports: [String] = []
            var wrapPointInfo = ""
            var firstWrapIdx: Int?
            var preWrapSample = ""

            for (i, ch) in text.enumerated() {
                if useKeyDown, let ev = NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: CACurrentMediaTime(),
                    windowNumber: rig.window.windowNumber, context: nil, characters: String(ch),
                    charactersIgnoringModifiers: String(ch), isARepeat: false, keyCode: 0
                ) {
                    field.keyDown(with: ev)
                } else {
                    field.insertText(String(ch), replacementRange: field.selectedRange())
                }
                rig.frame()
                rig.window.displayIfNeeded()
                CATransaction.flush()

                guard let lm = field.layoutManager, let tc = field.textContainer else { continue }
                lm.ensureLayout(for: tc)
                var lineCount = 0
                var lastLineUsed = CGRect.zero
                var lastLineGlyphRange = NSRange(location: 0, length: 0)
                lm.enumerateLineFragments(forGlyphRange: NSRange(location: 0, length: lm.numberOfGlyphs)) { _, used, _, gr, _ in
                    lineCount += 1
                    lastLineUsed = used
                    lastLineGlyphRange = gr
                }
                if lm.extraLineFragmentTextContainer != nil { lineCount += 1 }

                if firstWrapIdx == nil && lineCount >= 2 {
                    firstWrapIdx = i
                    wrapPointInfo = "wrapped@\(i) lineCount=\(lineCount) fieldH=\(compose.fieldHeight) clip=\(tv.clip.bounds) svContent=\(tv.scrollView.contentSize) svClipBounds=\(tv.scrollView.contentView.bounds) fieldFrame=\(field.frame) tcW=\(tc.size.width)"
                }

                let svOriginX = tv.scrollView.contentView.bounds.origin.x
                if abs(svOriginX) > 0.01 && originXReports.count < 3 {
                    originXReports.append("i=\(i) svOriginX=\(svOriginX)")
                }

                let wantH = min(ComposeView.height(lines: max(lineCount, 1), chips: false), ComposeView.maxHeight)
                if abs(compose.fieldHeight - wantH) > 0.5 && heightMismatchReports.count < 3 {
                    heightMismatchReports.append("i=\(i) lines=\(lineCount) fieldH=\(compose.fieldHeight) want=\(wantH) tcW=\(tc.size.width) textW=\(compose.textWidth)")
                }

                // Check pixels when within 120 pt of wrap or first 4 chars after wrap
                let nearRight = lastLineUsed.maxX > tc.size.width - 120
                let justWrapped = firstWrapIdx.map { i >= $0 && i <= $0 + 3 } ?? false
                if nearRight || justWrapped {
                    if let rep = renderCacheDisplay(tv.clip),
                       let layerImg = renderLayer(tv.clip.layer!, size: tv.clip.bounds.size, scale: 2) {
                        let origin = field.textContainerOrigin
                        let checkStart = max(lastLineGlyphRange.location, NSMaxRange(lastLineGlyphRange) - 20)
                        for g in checkStart..<NSMaxRange(lastLineGlyphRange) {
                            let charIdx = lm.characterIndexForGlyph(at: g)
                            let ns = field.string as NSString
                            if charIdx < ns.length, ns.character(at: charIdx) == 0x20 { continue }
                            var r = lm.boundingRect(forGlyphRange: NSRange(location: g, length: 1), in: tc)
                            r = r.offsetBy(dx: origin.x, dy: origin.y)
                            let rInClip = field.convert(r, to: tv.clip)
                            let lumaCache = maxLuma(in: rep, rect: rInClip.insetBy(dx: -1, dy: -1), viewSize: tv.clip.bounds.size)
                            let lumaLayer = maxLuma(in: layerImg, rect: rInClip.insetBy(dx: -1, dy: -1), scale: 2, viewHeight: tv.clip.bounds.height, flipY: false)
                            if (lumaCache < 60 || lumaLayer < 60) && missingGlyphReports.count < 5 {
                                let chStr = charIdx < ns.length ? ns.substring(with: NSRange(location: charIdx, length: 1)) : "?"
                                missingGlyphReports.append("i=\(i) g=\(g) ch='\(chStr)' rInClip=\(rInClip) clipW=\(tv.clip.bounds.width) lumaCache=\(lumaCache) lumaLayer=\(lumaLayer) fieldLayer=\(layerSummary(field.layer))")
                            }
                            if preWrapSample.isEmpty && g == NSMaxRange(lastLineGlyphRange) - 1 && lastLineUsed.maxX > tc.size.width - 25 {
                                preWrapSample = "preWrap@\(i) maxX=\(lastLineUsed.maxX)/\(tc.size.width) rInClip=\(rInClip) lumaCache=\(lumaCache) lumaLayer=\(lumaLayer) subs=\(field.subviews.map { "\(type(of: $0)):\($0.frame)" }) fieldLayer=\(layerSummary(field.layer))"
                            }
                        }
                    }
                }
                if let w = firstWrapIdx, i > w + 10 { break }
            }

            let typesets = compose.heightTypesets - typesetsBefore
            let places = compose.textView.fullPlaces - placesBefore
            lines.append("CASE \(label): \(wrapPointInfo) \(preWrapSample) typesets=\(typesets) places=\(places) originX=\(originXReports) hMismatch=\(heightMismatchReports) missingGlyphs=\(missingGlyphReports)")
        }

        // 2. Reproduce ComposerTextWidthTests.zoomAndResizeKeepTheLinesInsideTheClip(0.85)
        do {
            let rig = try await HomeChatRig(history: 0, width: 1100)
            defer { rig.stop() }
            rig.view.zoom = 0.85
            rig.frame()
            let compose = try #require(rig.view.controller.demo?.compose)
            let tv = compose.textView
            let field = tv.view
            _ = rig.window.makeFirstResponder(field)
            field.insertText(Self.sentence, replacementRange: field.selectedRange())
            rig.frame()
            rig.view.zoom = 1.1
            lines.append("ZOOM 0.85->1.1 BEFORE frame: clip=\(tv.clip.bounds.width) svFrame=\(tv.scrollView.frame.width) svContent=\(tv.scrollView.contentSize.width) tcW=\(field.textContainer?.size.width ?? -1) shown=\(tv.shownWidth)")
            rig.frame()
            lines.append("ZOOM 0.85->1.1 AFTER frame: clip=\(tv.clip.bounds.width) svFrame=\(tv.scrollView.frame.width) svContent=\(tv.scrollView.contentSize.width) tcW=\(field.textContainer?.size.width ?? -1) shown=\(tv.shownWidth)")
            tv.scrollView.tile()
            lines.append("ZOOM 0.85->1.1 AFTER tile: clip=\(tv.clip.bounds.width) svFrame=\(tv.scrollView.frame.width) svContent=\(tv.scrollView.contentSize.width) tcW=\(field.textContainer?.size.width ?? -1) shown=\(tv.shownWidth)")
        }

        // 3. Reproduce HomeComposerKeyCostTests diagnostics
        do {
            let rig = try await HomeChatRig(history: 12, width: 700, height: 900)
            defer { rig.stop() }
            let compose = try #require(rig.view.controller.demo?.compose)
            let field = compose.textView.view
            _ = rig.window.makeFirstResponder(field)
            let words = "the chief reads your note and starts on the work "
            field.insertText(String(repeating: "a short draft ", count: 14), replacementRange: field.selectedRange())
            rig.frame()

            func measure(_ label: String) {
                let clock = ContinuousClock()
                let p0 = compose.textView.fullPlaces
                let t0 = compose.heightTypesets
                var times: [Duration] = []
                for c in words {
                    let s = clock.now
                    field.insertText(String(c), replacementRange: field.selectedRange())
                    rig.window.contentView?.layoutSubtreeIfNeeded()
                    rig.window.displayIfNeeded()
                    CATransaction.flush()
                    times.append(clock.now - s)
                }
                let sorted = times.sorted()
                lines.append("KEYCOST \(label): p50=\(sorted[sorted.count/2]) p90=\(sorted[sorted.count*9/10]) places=\(compose.textView.fullPlaces - p0) typesets=\(compose.heightTypesets - t0) wraps=\(compose.textView.wrapsAtShownWidth) clipW=\(compose.textView.clip.bounds.width) svW=\(compose.textView.scrollView.contentSize.width) tcW=\(field.textContainer?.size.width ?? -1)")
            }
            measure("short")
            let paragraphs = String(repeating: "the quick brown fox jumps over the lazy dog, one line of a long draft\n", count: 145)
            field.insertText(paragraphs, replacementRange: NSRange(location: 0, length: 0))
            field.setSelectedRange(NSRange(location: (field.string as NSString).length, length: 0))
            rig.frame()
            measure("long10k")
            // Also check one 8k-char single paragraph
            let rig2 = try await HomeChatRig(history: 12, width: 700, height: 900)
            defer { rig2.stop() }
            let compose2 = try #require(rig2.view.controller.demo?.compose)
            let field2 = compose2.textView.view
            _ = rig2.window.makeFirstResponder(field2)
            let paraSentence = "the chief reads your note and starts on the work in a new workspace "
            let paraWords = "and then it reports back with what it found "
            field2.insertText(String(repeating: paraSentence, count: 3), replacementRange: field2.selectedRange())
            rig2.frame()
            func measure2(_ label: String) {
                let clock = ContinuousClock()
                let p0 = compose2.textView.fullPlaces
                let t0 = compose2.heightTypesets
                var times: [Duration] = []
                for c in paraWords {
                    let s = clock.now
                    field2.insertText(String(c), replacementRange: field2.selectedRange())
                    rig2.window.contentView?.layoutSubtreeIfNeeded()
                    rig2.window.displayIfNeeded()
                    CATransaction.flush()
                    times.append(clock.now - s)
                }
                let sorted = times.sorted()
                lines.append("KEYCOST2 \(label): p50=\(sorted[sorted.count/2]) p90=\(sorted[sorted.count*9/10]) places=\(compose2.textView.fullPlaces - p0) typesets=\(compose2.heightTypesets - t0) wraps=\(compose2.textView.wrapsAtShownWidth)")
            }
            measure2("shortPara")
            field2.insertText(String(repeating: paraSentence, count: 120), replacementRange: NSRange(location: 0, length: 0))
            field2.setSelectedRange(NSRange(location: (field2.string as NSString).length, length: 0))
            rig2.frame()
            measure2("longPara8k")
        }

        let report = lines.joined(separator: "\n")
        Issue.record("PROBE_REPORT:\n\(report)")
    }
}
