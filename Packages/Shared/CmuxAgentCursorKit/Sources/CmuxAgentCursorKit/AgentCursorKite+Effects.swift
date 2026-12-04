// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import QuartzCore

/// What each step shows where it happens: ripples, a press, a shake, scroll marks, look
/// brackets, a drag's trail, the comet behind a glide and the "here I am" spotlight. Points and
/// rects are in the host's coordinates. Each effect layer removes itself after its display time.
extension AgentCursorKite {
    /// One ripple per click, 90 ms apart (each later one wider, so a still frame shows how many);
    /// a right click's ring is dashed, a middle click's small. The pointer presses. Mid-glide, both
    /// wait until the pointer lands (``timeToArrival``).
    public func ripple(button: String = "left", count: Int = 1, animated: Bool, speed: Double) {
        guard let center = tip else { return }
        let landing = animated ? timeToArrival : 0
        let radius: CGFloat = button == "middle" ? 10 : 15
        for n in 0..<max(1, min(count, 3)) {
            let ring = effect(CAShapeLayer())
            let r = radius + CGFloat(n) * 7
            ring.path = CGPath(ellipseIn: CGRect(x: -r, y: -r, width: r * 2, height: r * 2), transform: nil)
            ring.position = center
            ring.fillColor = Self.blue.withAlphaComponent(n == 0 ? 0.2 : 0).cgColor
            ring.strokeColor = Self.blue.cgColor
            ring.lineWidth = 2
            if button == "right" { ring.lineDashPattern = [4, 3] }
            let lifetime = 0.45 / max(speed, 0.25)
            let delay = landing + Double(n) * 0.09 / max(speed, 0.25)
            if animated {
                // motion: allow gated by the host's switches and Reduce Motion (`animated`), speed from the app's animation speed.
                let grow = CABasicAnimation(keyPath: "transform.scale")
                grow.fromValue = 0.25
                grow.toValue = 1.5
                // motion: allow the same gated ripple.
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = 1
                fade.toValue = 0
                // motion: allow the same gated ripple.
                let group = CAAnimationGroup()
                group.animations = [grow, fade]
                group.duration = lifetime
                group.beginTime = CACurrentMediaTime() + delay
                group.fillMode = .both
                group.isRemovedOnCompletion = false
                group.timingFunction = CAMediaTimingFunction(name: .easeOut)
                ring.add(group, forKey: "ripple")
            }
            remove([ring], after: animated ? lifetime + delay : 0.35)
        }
        press(animated: animated, speed: speed, after: landing)
    }

    /// The pointer dips as it presses (a click or a key): a happy squish around the tip.
    public func press(animated: Bool, speed: Double, after delay: CFTimeInterval = 0) {
        guard animated else { return }
        // motion: allow called only from gated, animated motion (the host's switches, Reduce Motion, animation speed).
        let squash = CAKeyframeAnimation(keyPath: "transform")
        squash.values = [CATransform3DIdentity, CATransform3DMakeScale(1.1, 0.84, 1), CATransform3DMakeScale(0.95, 1.06, 1),
                         CATransform3DIdentity].map { NSValue(caTransform3D: $0) }
        squash.keyTimes = [0, 0.3, 0.65, 1]
        squash.duration = 0.3 / max(speed, 0.25)
        if delay > 0 { squash.beginTime = CACurrentMediaTime() + delay }
        figure.add(squash, forKey: "squish")
    }

    /// A refused step: the pointer shakes no.
    public func shake(animated: Bool, speed: Double) {
        guard animated else { return }
        // motion: allow called only when the host's switches and Reduce Motion allow animation.
        let shake = CAKeyframeAnimation(keyPath: "transform.translation.x")
        shake.values = [0, -5, 5, -3, 3, 0]
        shake.duration = 0.32 / max(speed, 0.25)
        figure.add(shake, forKey: "shake")
    }

    /// A short swell (the agent looked at something).
    public func pulse(speed: Double) {
        // motion: allow called only when the host's switches and Reduce Motion allow animation.
        let pulse = CABasicAnimation(keyPath: "transform.scale")
        pulse.fromValue = 1
        pulse.toValue = 1.18
        pulse.autoreverses = true
        pulse.duration = 0.16 / max(speed, 0.25)
        figure.add(pulse, forKey: "pulse")
    }

    /// Three chevrons by the pointer, running in the scroll's direction (`v.dy` > 0: down the
    /// page), left of the pointer for vertical scrolls and above it for horizontal ones: clear of
    /// the name tag.
    public func scrollMarks(_ v: CGVector, animated: Bool, speed: Double) {
        guard let origin = tip else { return }
        // `up` is the host's upward y direction.
        let up: CGFloat = yDown ? -1 : 1
        let vertical = abs(v.dy) >= abs(v.dx)
        let sign: CGFloat = vertical ? (v.dy >= 0 ? -up : up) : (v.dx >= 0 ? 1 : -1)
        let lifetime = 0.6 / max(speed, 0.25)
        for n in 0..<3 {
            let mark = effect(CAShapeLayer())
            let path = CGMutablePath()
            if vertical {
                path.move(to: CGPoint(x: -5, y: -2.5 * sign))
                path.addLine(to: CGPoint(x: 0, y: 2.5 * sign))
                path.addLine(to: CGPoint(x: 5, y: -2.5 * sign))
            } else {
                path.move(to: CGPoint(x: -2.5 * sign, y: -5))
                path.addLine(to: CGPoint(x: 2.5 * sign, y: 0))
                path.addLine(to: CGPoint(x: -2.5 * sign, y: 5))
            }
            mark.path = path
            mark.strokeColor = Self.blue.cgColor
            mark.lineWidth = 2.25
            mark.lineCap = .round
            mark.lineJoin = .round
            mark.fillColor = nil
            let step = CGFloat(n) * 8 * sign
            mark.position = vertical ? CGPoint(x: origin.x - 14, y: origin.y - 10 * up + step)
                                     : CGPoint(x: origin.x + 4 + step, y: origin.y + 12 * up)
            let delay = Double(n) * 0.07 / max(speed, 0.25)
            if animated {
                // motion: allow gated by `animated` (the host's switches, Reduce Motion), speed from the app's animation speed.
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = 0
                fade.toValue = 1
                fade.autoreverses = true
                fade.duration = lifetime / 2
                fade.beginTime = CACurrentMediaTime() + delay
                fade.fillMode = .both
                fade.isRemovedOnCompletion = false
                mark.add(fade, forKey: "run")
            }
            remove([mark], after: animated ? lifetime + 0.25 : 0.5)
        }
    }

    /// Corner brackets around what the agent looks at (`rect`, host coordinates).
    public func lookFrame(_ rect: CGRect, animated: Bool, speed: Double) {
        let box = rect.insetBy(dx: -3, dy: -3)
        let arm = min(22, box.width / 4, box.height / 4)
        let path = CGMutablePath()
        for (corner, dx, dy) in [(CGPoint(x: box.minX, y: box.minY), 1.0, 1.0), (CGPoint(x: box.maxX, y: box.minY), -1.0, 1.0),
                                 (CGPoint(x: box.minX, y: box.maxY), 1.0, -1.0), (CGPoint(x: box.maxX, y: box.maxY), -1.0, -1.0)] {
            path.move(to: CGPoint(x: corner.x + arm * dx, y: corner.y))
            path.addLine(to: corner)
            path.addLine(to: CGPoint(x: corner.x, y: corner.y + arm * dy))
        }
        let brackets = effect(CAShapeLayer())
        brackets.path = path
        brackets.strokeColor = Self.blue.cgColor
        brackets.lineWidth = 3
        brackets.lineCap = .round
        brackets.lineJoin = .round
        brackets.fillColor = nil
        brackets.shadowColor = Self.blue.cgColor
        brackets.shadowOpacity = 0.55
        brackets.shadowRadius = 5
        brackets.shadowOffset = .zero
        let lifetime = 0.7 / max(speed, 0.25)
        if animated {
            // motion: allow gated by `animated` (the host's switches, Reduce Motion), speed from the app's animation speed.
            let fade = CAKeyframeAnimation(keyPath: "opacity")
            fade.values = [0, 1, 1, 0]
            fade.keyTimes = [0, 0.15, 0.6, 1]
            fade.duration = lifetime
            fade.isRemovedOnCompletion = false
            fade.fillMode = .forwards
            brackets.add(fade, forKey: "look")
        }
        remove([brackets], after: animated ? lifetime : 0.5)
    }

    /// A drag: a dotted trail from `start` to `end` with dots at both ends, and the pointer
    /// moving along it once it reaches `start` (a glide there plays first).
    public func drag(from start: CGPoint, to end: CGPoint, animated: Bool, speed: Double) {
        let wait = glide(to: start, animated: animated, speed: speed)
        let trail = effect(CAShapeLayer())
        let path = CGMutablePath()
        path.move(to: start)
        path.addLine(to: end)
        trail.path = path
        trail.strokeColor = Self.blue.withAlphaComponent(0.9).cgColor
        trail.lineWidth = 2.5
        trail.lineCap = .round
        trail.lineDashPattern = [1, 6]
        trail.fillColor = nil
        let ends = effect(CAShapeLayer())
        let dots = CGMutablePath()
        dots.addEllipse(in: CGRect(x: start.x - 4, y: start.y - 4, width: 8, height: 8))
        dots.addEllipse(in: CGRect(x: end.x - 5, y: end.y - 5, width: 10, height: 10))
        ends.path = dots
        ends.fillColor = Self.blue.cgColor
        ends.strokeColor = NSColor.white.cgColor
        ends.lineWidth = 1.5
        let lifetime = 1.1 / max(speed, 0.25)
        guard animated else {
            place(at: end)
            remove([trail, ends], after: 0.6)
            return
        }
        // The pointer ends at `end`. Setting the model position leaves a glide to `start` playing;
        // the drag's own move begins when that glide lands.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        body.position = end
        CATransaction.commit()
        moveTip(to: end)
        let begin = CACurrentMediaTime() + wait
        // motion: allow gated by `animated` (the host's switches, Reduce Motion), speed from the app's animation speed.
        let draw = CABasicAnimation(keyPath: "strokeEnd")
        draw.fromValue = 0
        draw.toValue = 1
        draw.duration = 0.35 / max(speed, 0.25)
        draw.beginTime = begin
        draw.fillMode = .backwards
        trail.add(draw, forKey: "draw")
        // motion: allow the same gated drag: the pointer follows the trail.
        let along = CABasicAnimation(keyPath: "position")
        along.fromValue = NSValue(point: start)
        along.toValue = NSValue(point: end)
        along.duration = draw.duration
        along.beginTime = begin
        along.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        body.add(along, forKey: "drag")
        landAt(begin + along.duration)
        Self.fadeOut([trail, ends], after: wait + lifetime * 0.6, duration: lifetime * 0.4)
        remove([trail, ends], after: wait + lifetime)
    }

    /// Rings spread from the tip three times and the pointer squishes: "here I am".
    public func spotlight(animated: Bool, speed: Double) {
        guard let center = tip else { return }
        let lifetime = 0.9 / max(speed, 0.25)
        for n in 0..<3 {
            let ring = effect(CAShapeLayer())
            let r: CGFloat = 46
            ring.path = CGPath(ellipseIn: CGRect(x: -r, y: -r, width: r * 2, height: r * 2), transform: nil)
            ring.position = center
            ring.fillColor = Self.blue.withAlphaComponent(n == 0 ? 0.14 : 0).cgColor
            ring.strokeColor = Self.blue.cgColor
            ring.lineWidth = 3
            let delay = Double(n) * 0.28 / max(speed, 0.25)
            if animated {
                // motion: allow gated by `animated` (the host's switches, Reduce Motion), speed from the app's animation speed.
                let grow = CABasicAnimation(keyPath: "transform.scale")
                grow.fromValue = 0.15
                grow.toValue = 1
                // motion: allow the same gated spotlight.
                let fade = CAKeyframeAnimation(keyPath: "opacity")
                fade.values = [0, 1, 0]
                fade.keyTimes = [0, 0.2, 1]
                // motion: allow the same gated spotlight.
                let group = CAAnimationGroup()
                group.animations = [grow, fade]
                group.duration = lifetime
                group.beginTime = CACurrentMediaTime() + delay
                group.fillMode = .both
                group.isRemovedOnCompletion = false
                group.timingFunction = CAMediaTimingFunction(name: .easeOut)
                ring.add(group, forKey: "spotlight")
            }
            remove([ring], after: animated ? lifetime + delay : 1.2)
        }
        press(animated: animated, speed: speed)
    }

    /// A fading trail of the path the cursor just travelled, like a comet's tail: it follows the
    /// pointer (the same keyframes as its glide) and is longer the farther it goes (a quarter of
    /// the way, 24 to 320 points), thick and bright at the pointer and thinner and fainter behind
    /// it, then draws into the pointer once it arrives.
    func comet(along points: [CGPoint], duration: CFTimeInterval, speed: Double) {
        guard points.count >= 2 else { return }
        var cumulative: [CGFloat] = [0]
        for i in 1..<points.count {
            cumulative.append(cumulative[i - 1] + hypot(points[i].x - points[i - 1].x, points[i].y - points[i - 1].y))
        }
        guard let total = cumulative.last, total >= 8 else { return }
        let path = CGMutablePath()
        path.addLines(between: points)
        let trailLength = min(max(total * 0.25, 24), 320)
        let catchUp = 0.32 / max(speed, 0.25)
        let whole = duration + catchUp
        // The head's progress along the path at each glide keyframe (the glide's keyTimes are even).
        let head = cumulative.map { Double($0 / total) }
        let headTimes = head.indices.map { Double($0) / Double(max(head.count - 1, 1)) * duration / whole }
        // Three strokes, newest thickest: together a trail that fades and thins behind the pointer.
        let strands: [(width: CGFloat, alpha: CGFloat, share: CGFloat)] = [(5, 0.42, 0.4), (3.4, 0.24, 0.72), (2, 0.12, 1)]
        for strand in strands {
            let trail = effect(CAShapeLayer())
            trail.path = path
            trail.fillColor = nil
            trail.strokeColor = Self.blue.withAlphaComponent(strand.alpha).cgColor
            trail.lineWidth = strand.width
            trail.lineCap = .round
            trail.lineJoin = .round
            trail.strokeStart = 1
            trail.strokeEnd = 1
            let lag = Double(trailLength * strand.share / total)
            // motion: allow called only from the gated, animated glide (the host's switches, Reduce Motion, animation speed).
            let end = CAKeyframeAnimation(keyPath: "strokeEnd")
            end.values = head + [1]
            end.keyTimes = (headTimes + [1]).map { NSNumber(value: $0) }
            // motion: allow the same gated glide: the tail end follows the head, `lag` behind.
            let start = CAKeyframeAnimation(keyPath: "strokeStart")
            start.values = head.map { max($0 - lag, 0) } + [1]
            start.keyTimes = end.keyTimes
            // motion: allow the same gated glide.
            let group = CAAnimationGroup()
            group.animations = [end, start]
            group.duration = whole
            group.isRemovedOnCompletion = false
            group.fillMode = .forwards
            trail.add(group, forKey: "comet")
            remove([trail], after: whole + 0.05)
        }
    }

    /// The comet as a still (offscreen renders): the last stretch of a straight move from `from`
    /// to the tip, fading behind it.
    public func stillTrail(from: CGPoint) {
        guard let to = tip else { return }
        let total = hypot(to.x - from.x, to.y - from.y)
        guard total >= 8 else { return }
        let trailLength = min(max(total * 0.25, 24), 320)
        let strands: [(width: CGFloat, alpha: CGFloat, share: CGFloat)] = [(5, 0.42, 0.4), (3.4, 0.24, 0.72), (2, 0.12, 1)]
        for strand in strands {
            let trail = effect(CAShapeLayer())
            let path = CGMutablePath()
            path.move(to: from)
            path.addLine(to: to)
            trail.path = path
            trail.fillColor = nil
            trail.strokeColor = Self.blue.withAlphaComponent(strand.alpha).cgColor
            trail.lineWidth = strand.width
            trail.lineCap = .round
            trail.strokeStart = max(1 - trailLength * strand.share / total, 0)
            trail.strokeEnd = 1
        }
    }
}
