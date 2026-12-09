import AppKit
import CmuxNextDesign

// A tab whose width moves (open, close, a reflow) shows its parts as a per-frame relayout would:
// the icon stays at the leading edge, the x rides the trailing edge, the title's fade follows the
// end, and each part shows or hides at the width it does at rest. The main thread lays the parts
// out once per sample of the width path when the move starts (or retargets), and the render server
// plays the samples; nothing runs per frame (perf I7).
extension TabCell {
    /// The keyframes a moving width added to the parts, removed when the path ends.
    struct InnerPath {
        var end: CFTimeInterval
        var layers: [CALayer]
        /// The path opens the tab (it grows from nothing): its parts hold their rest form and the pill reveals them.
        var opens = false
        /// The opening tab's reveal: the root's mask, its pill's growing trailing edge (`revealOpening`).
        var clip: CALayer?
    }

    /// The opening tab's reveal, while it opens (`InnerPath.clip`).
    var openClip: CALayer? { innerPath?.clip }

    /// One part's geometry at one sample.
    private struct Part {
        var position: CGPoint
        var size: CGSize
        var opacity: Float
    }

    static let innerKeyPrefix = "tab.inner."

    /// Re-times the parts to the width path from `now` to `end` (every strip move on the root's
    /// size summed, `MotionPath`), replacing the keyframes of an earlier path: a move that starts over
    /// a running one, a hover or a selection change mid-move start from what is on screen.
    func retimeInner(_ path: MotionPath, now: CFTimeInterval, end: CFTimeInterval) {
        titleFade.stopMarquee(animated: false)
        // What shows on screen now (before this layout): the start of the path as the user sees it.
        // The first sample is laid out in the new state (a tab that lost its selection has no x
        // there), so it is not the start form.
        let shownNow = Set((layer.sublayers ?? []).filter { ($0.presentation() ?? $0).opacity > 0.001 }.map(ObjectIdentifier.init))
        let times = MotionPath.times(from: now, to: end, count: MotionPath.sampleCount(seconds: end - now))
        let modelWidth = layer.bounds.width
        // Each sample's width in device pixels; the last is the model width.
        let keys = times.indices.map { index in
            Int(((index == times.count - 1 ? modelWidth : max(0, path.value(at: times[index]).x)) * scale).rounded())
        }
        func resolved(_ width: CGFloat) -> TabChromeVisibility {
            TabChromeVisibility.resolve(width: width, isPinned: item.isPinned, isSelected: isSelected, isHovered: isHovered,
                                        isClosable: item.isClosable, hasStatus: hasStatusMark, style: style, metrics: metrics)
        }
        // An opening tab (growing from nothing, or retimed while it still does: a selection after the insert, a
        // move over the open) shows its rest form from its first visible frame, laid out at rest and revealed by
        // its growing pill (`openClip`): no part it lacks at rest, none that changes. Before, it took each
        // sample's form: its icon alone, then its icon and the x where the title belongs (a narrow selected
        // tab's x) for a frame, then its title (Leo 2026-11-23, ask-3fda3b3a7e: "the animations are weird").
        let restForm = resolved(modelWidth)
        let opens = closingVisibility == nil && !restForm.isHidden
            && (innerPath?.opens == true || resolved(CGFloat(keys[0]) / scale).isHidden)
        // The form of every sample, chosen for the whole path before any is laid out: each part
        // changes at most once between what shows now and the rest form at the end.
        let forms: [TabChromeVisibility?] = closingVisibility != nil ? keys.map { _ in nil }
            : opens ? keys.map { _ in restForm } : TabChromeVisibility.path(
            widths: keys.map { CGFloat($0) / scale },
            from: shownForm(shownNow),
            isPinned: item.isPinned, isSelected: isSelected, isHovered: isHovered, isClosable: item.isClosable,
            hasStatus: hasStatusMark, style: style, metrics: metrics
        )
        // Samples memoized by device pixel and form: a tab that shrinks a few points lays out a few times.
        struct SampleKey: Hashable { var pixel: Int; var form: TabChromeVisibility? }
        typealias Sample = (parts: [ObjectIdentifier: Part], title: TitleFade.Sample?, form: TabChromeVisibility, reveal: [CGRect])
        var byPixel: [SampleKey: Sample] = [:]
        var order: [CALayer] = []
        var known: Set<ObjectIdentifier> = []
        var samples: [Sample] = []
        func record() -> Sample {
            var parts: [ObjectIdentifier: Part] = [:]
            for part in layer.sublayers ?? [] {
                let id = ObjectIdentifier(part)
                if known.insert(id).inserted { order.append(part) }
                parts[id] = Part(position: part.position, size: part.bounds.size, opacity: part.opacity)
            }
            let feet = runsIntoCard && gooFill == nil ? min(CornerFlush.current.feetRadius, cornerFoot + 1) : 0
            return (parts, pathTitle, visibility, opens ? Self.revealRects(pill: backgroundLayer.frame, separator: separatorLayer.frame, feet: feet) : [])
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        for (pixel, form) in zip(keys, forms) {
            let key = SampleKey(pixel: pixel, form: form)
            if let sample = byPixel[key] {
                samples.append(sample)
                continue
            }
            layoutParts(slotWidth: CGFloat(pixel) / scale, onPath: true, form: form)
            let sample = record()
            byPixel[key] = sample
            samples.append(sample)
        }
        // The model values: the parts at the target width (the last sample's, the rest form).
        layoutParts(slotWidth: modelWidth, onPath: true)
        let rest = record()
        removeInnerKeyframes()
        var clip: CALayer?
        // The parts that draw the tab's shape follow its width (made by now, the feet too); an opening tab's
        // content holds its rest layout.
        let shapeParts = Set(([backgroundLayer, separatorLayer, cornerFeetLayer, needsYouGlowLayer] as [CALayer?]).compactMap { $0.map(ObjectIdentifier.init) })
        // Where the parts change form (the x or the title shows or hides, the content centers, the title
        // starts to clip), they jump at the next sample's time as a relayout per frame does; between, they
        // move with the width. An opening tab's content never changes form.
        let steps: Set<Int> = opens ? [] : Set(samples.indices.dropLast().filter { index in
            samples[index].form != samples[index + 1].form
                || samples[index].title?.geometry.isTruncated != samples[index + 1].title?.geometry.isTruncated
        })
        for part in order where part !== titleLayer {
            let id = ObjectIdentifier(part)
            // An opening tab's content rests from its first frame; the growing pill reveals it (`openClip`).
            if opens, !shapeParts.contains(id) { continue }
            // A part made at a later sample shows nothing before it.
            let first = samples.lazy.compactMap { $0.parts[id] }.first ?? Part(position: part.position, size: part.bounds.size, opacity: 0)
            var values = samples.map { $0.parts[id] ?? Part(position: first.position, size: first.size, opacity: 0) }
            // A part hidden on screen now and at the end stays hidden: a form that fits only between
            // the ends (the x leaves before the width does) is a transient of the sampling.
            if !shownNow.contains(id), values.last?.opacity == 0 { for index in values.indices { values[index].opacity = 0 } }
            addKeyframes(values, times: times, steps: steps, to: part)
        }
        if opens {
            // The title rests from the first frame too: no fade sweeping its letters, no frame without it.
            titleFade.follow(samples.map { _ in rest.title }, times: times)
            clip = revealOpening(samples.map(\.reveal), rest: rest.reveal, times: times)
        } else {
            // The title shows where the path's form has it (it shows or hides once); its geometry is the
            // fade's (`TitleFade.follow`), so a title shown at either end fades with the width.
            let titles = Self.titlesShownOnce(samples.map(\.title))
            let titleShown = titles.map { $0 != nil }
            if titleShown.contains(true), titleShown.contains(false),
               let animation = MotionPath.keyframes("opacity", values: titleShown.map { NSNumber(value: $0 ? 1 : 0) }, times: times, on: titleLayer, discrete: true) {
                titleLayer.add(animation, forKey: Self.innerKeyPrefix + "opacity")
            }
            titleFade.follow(titles, times: times, steps: steps)
            endOpenClip()
        }
        innerPath = InnerPath(end: end, layers: order, opens: opens, clip: opens ? clip : nil)
    }

    /// Where an opening tab shows at one sample, in its layer: everything left of its pill's trailing edge (the
    /// icon, the title, the pill's leading fillet and its run into the card), its separator, and the trailing
    /// fillet `feet` wide under the pill's corner (`TabCell+CornerFeet`; 0 without one).
    static func revealRects(pill: CGRect, separator: CGRect, feet: CGFloat) -> [CGRect] {
        let reach: CGFloat = 256
        return [CGRect(x: -reach, y: -reach, width: reach + max(0, pill.maxX), height: 2 * reach + pill.height), separator,
                CGRect(x: max(0, pill.maxX), y: pill.height - feet, width: feet, height: feet + reach)]
    }

    /// Clips the opening tab to `samples` (the `revealRects` of each sample), ending at `rest`. The clip is the
    /// root's mask, so the parts keep their rest layout and the pill's trailing edge uncovers them as it grows.
    private func revealOpening(_ samples: [[CGRect]], rest: [CGRect], times: [CFTimeInterval]) -> CALayer {
        let clip = openClip ?? CALayer()
        clip.actions = Self.noActions
        // A tab the selected pill crosses keeps its occlusion mask (`occlude` puts this one back after it).
        if layer.mask == nil || layer.mask === clip { layer.mask = clip }
        clip.frame = CGRect(origin: .zero, size: layer.bounds.size)
        while (clip.sublayers?.count ?? 0) < rest.count {
            let part = CALayer()
            part.actions = Self.noActions
            part.backgroundColor = NSColor.black.cgColor
            clip.addSublayer(part)
        }
        for (index, part) in (clip.sublayers ?? []).enumerated() where index < rest.count {
            part.removeAllAnimations()
            part.frame = rest[index]
            let rects = samples.map { $0.indices.contains(index) ? $0[index] : rest[index] }
            if let positions = MotionPath.keyframes("position", values: rects.map { NSValue(point: CGPoint(x: $0.midX, y: $0.midY)) },
                                                    times: times, on: part) {
                part.add(positions, forKey: Self.innerKeyPrefix + "position")
            }
            if let sizes = MotionPath.keyframes("bounds.size", values: rects.map { NSValue(size: $0.size) }, times: times, on: part) {
                part.add(sizes, forKey: Self.innerKeyPrefix + "size")
            }
        }
        return clip
    }

    /// The open ended or gave way (a close, a width set at once): the tab draws unclipped again.
    func endOpenClip() {
        guard let openClip else { return }
        if layer.mask === openClip { layer.mask = nil }
        innerPath?.clip = nil
    }

    /// A title that appears along a path that does not open the tab (a tab widening back to a title from its
    /// icon alone) shows once, as it rests, at the first sample that shows as much of it as the end does. Shown
    /// at every sample it widened through, its fade swept across the letters as the tab grew ("New Tab" read
    /// N, Ne, New, New and a fragment: Leo 2026-11-23, "a weird rewritten thing ... and the animations are
    /// weird"). A title shown at the path's start (a neighbour making room, a close) still follows its width.
    /// An opening tab's title rests from its first frame instead (`revealOpening`).
    static func titlesShownOnce(_ titles: [TitleFade.Sample?]) -> [TitleFade.Sample?] {
        guard titles.count > 1, titles.first == .some(nil), let target = titles.last ?? nil else { return titles }
        let rest = target.geometry.isTruncated ? target.geometry.fadeEnd : .infinity
        return titles.map { title in
            guard let title else { return nil }
            let shown = title.geometry.isTruncated ? title.geometry.fadeEnd : .infinity
            return shown >= rest - 0.5 ? title : nil
        }
    }

    /// The form on screen now, from what the parts show (`shown`: the parts whose presentation is
    /// visible): the start of a width path as the user sees it, also mid-way through an earlier path.
    private func shownForm(_ shown: Set<ObjectIdentifier>) -> TabChromeVisibility {
        func on(_ part: CALayer?) -> Bool { part.map { shown.contains(ObjectIdentifier($0)) } ?? false }
        let title = on(titleLayer)
        // A spinner that fades out (`isSpinnerExiting`) no longer stands for the icon.
        return TabChromeVisibility(showsIcon: on(iconLayer) || (!isSpinnerExiting && on(spinnerLayer?.layer)), showsTitle: title,
                                   showsClose: on(closeGlyphLayer), centersContent: !title)
    }

    /// The path ended or was cut (a cancelled move, a width set at once): the keyframes come off.
    func endInnerPath() {
        guard innerPath != nil else { return }
        removeInnerKeyframes()
        titleFade.stopFollowing()
        endOpenClip()
        innerPath = nil
    }

    private func removeInnerKeyframes() {
        for part in innerPath?.layers ?? [] { removeInnerKeyframes(of: part) }
    }

    private func removeInnerKeyframes(of part: CALayer) {
        for key in part.animationKeys() ?? [] where key.hasPrefix(Self.innerKeyPrefix) { part.removeAnimation(forKey: key) }
    }

    /// Keyframes of each value that changes along the path (geometry linear between frames, opacity
    /// held until the next frame, as a relayout per frame shows it).
    private func addKeyframes(_ values: [Part], times: [CFTimeInterval], steps: Set<Int>, to part: CALayer) {
        func varies<T>(_ read: (Part) -> T, _ differ: (T, T) -> Bool) -> Bool {
            guard let first = values.first.map(read) else { return false }
            return values.contains { differ(read($0), first) }
        }
        let movesPosition: Bool = varies({ (part: Part) -> CGPoint in part.position }, { (a: CGPoint, b: CGPoint) -> Bool in
            let dx: CGFloat = abs(a.x - b.x), dy: CGFloat = abs(a.y - b.y)
            return dx > 0.01 || dy > 0.01
        })
        let changesSize: Bool = varies({ (part: Part) -> CGSize in part.size }, { (a: CGSize, b: CGSize) -> Bool in
            let dw: CGFloat = abs(a.width - b.width), dh: CGFloat = abs(a.height - b.height)
            return dw > 0.01 || dh > 0.01
        })
        let fades: Bool = varies({ (part: Part) -> Float in part.opacity }, { (a: Float, b: Float) -> Bool in abs(a - b) > 0.001 })
        if movesPosition,
           let animation = MotionPath.keyframes("position", values: values.map { NSValue(point: $0.position) }, times: times, on: part, steps: steps) {
            part.add(animation, forKey: Self.innerKeyPrefix + "position")
        }
        if changesSize,
           let animation = MotionPath.keyframes("bounds.size", values: values.map { NSValue(size: $0.size) }, times: times, on: part, steps: steps) {
            part.add(animation, forKey: Self.innerKeyPrefix + "size")
        }
        if fades,
           let animation = MotionPath.keyframes("opacity", values: values.map { NSNumber(value: $0.opacity) }, times: times, on: part, discrete: true) {
            part.add(animation, forKey: Self.innerKeyPrefix + "opacity")
        }
    }
}
