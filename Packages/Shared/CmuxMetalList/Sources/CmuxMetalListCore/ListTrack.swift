import Foundation

// Core Animation's springs in closed form, and a value made of additive terms as a layer with additive animations is:
// the Mac sidebar's row views move on `CASpringAnimation`s (`SidebarDragSpring`), and the Metal list draws the same
// curves frame for frame only if it evaluates them the way the render server does, from the same begin time.

extension ListSpring {
    /// The spring's progress from its start (0) to its end (1) `time` seconds in: the damped harmonic oscillator a
    /// `CASpringAnimation` runs with mass 1, no initial velocity, `stiffness` (2 pi / response)^2 and `damping`
    /// 2 x dampingFraction x 2 pi / response (the design's `SpringParameters`). The arithmetic is
    /// `MotionPath.springProgress`'s, step for step, so the two agree to the last bit for the same constants.
    public func progress(at time: Double) -> Double {
        let omegaParameter = 2 * .pi / max(response, 0.001)
        let stiffness = omegaParameter * omegaParameter, damping = 2 * dampingFraction * omegaParameter, mass = 1.0
        let omega = (stiffness / mass).squareRoot()
        let zeta = damping / (2 * (stiffness * mass).squareRoot())
        let velocity = 0.0
        let t = max(0, time)
        // d: the travel left (1 at the start), with d'(0) = -velocity.
        let left: Double
        if zeta < 1 {
            let damped = omega * (1 - zeta * zeta).squareRoot()
            left = exp(-zeta * omega * t) * (cos(damped * t) + (zeta * omega - velocity) / damped * sin(damped * t))
        } else if zeta == 1 {
            left = exp(-omega * t) * (1 + (omega - velocity) * t)
        } else {
            let root = (zeta * zeta - 1).squareRoot()
            let r1 = -omega * (zeta - root), r2 = -omega * (zeta + root)
            let a = (-velocity - r2) / (r1 - r2)
            left = a * exp(r1 * t) + (1 - a) * exp(r2 * t)
        }
        return 1 - left
    }

    /// Seconds until a unit step stays within `fraction` of its target: the `duration` the sidebar gives its
    /// `CASpringAnimation`s (`settlingTime(within: 0.002)`), after which the animation is gone and the model shows.
    /// `SpringParameters.settlingTime(within:)`, step for step.
    public func settlingTime(within fraction: Double) -> Double {
        let omega = 2 * .pi / max(response, 0.001)
        let zeta = max(dampingFraction, 0.05)
        if zeta >= 0.999 {
            // Critically damped: (1 + wt) e^{-wt} = fraction, solved by fixed point.
            var x = 1.0
            for _ in 0..<32 { x = log((1 + x) / fraction) }
            guard zeta > 1 else { return x / omega }
            // Overdamped: the monotone residual in dimensionless time, bracketed by x / a.
            let root = sqrt((zeta - 1) * (zeta + 1))
            let a = 1 / (zeta + root), gap = 2 * root
            var lo = 0.0, hi = x / a
            for _ in 0..<24 {
                let mid = (lo + hi) / 2
                let residual = exp(-a * mid) * (1 - a * expm1(-gap * mid) / gap)
                if residual > fraction { lo = mid } else { hi = mid }
            }
            return hi / omega
        }
        return -log(fraction * sqrt(1 - zeta * zeta)) / (zeta * omega)
    }
}

/// One animated number as a Core Animation layer draws it: a model value (`target`) plus terms, each a jump that
/// animates out from its begin time along its curve. An additive change keeps the terms in flight and adds one more,
/// so the value drawn is continuous; a non-additive one (`restart`) replaces them, as an animation added under a key
/// replaces the one running there. Before a term's begin it holds its whole jump (`fillMode` backwards); at its
/// duration it is gone. A pure function of time: a frame for any time draws the same thing.
public struct ListTrack: Sendable {
    public struct Term: Sendable {
        public var delta: Double
        public var begin: Double
        public var curve: ListCurve
        public var duration: Double

        /// The part of `delta` still drawn at `time`: 1 before the begin, 0 from the duration on.
        public func left(at time: Double) -> Double {
            let elapsed = time - begin
            if elapsed <= 0 { return 1 }
            if elapsed >= duration { return 0 }
            switch curve {
            case let .spring(spring): return 1 - spring.progress(at: elapsed)
            case let .timing(duration, bezier): return 1 - bezier.value(at: elapsed / duration)
            case .none: return 0
            }
        }
    }

    public private(set) var target: Double
    public private(set) var terms: [Term] = []

    public init(_ value: Double) { target = value }

    public var isAnimating: Bool { !terms.isEmpty }

    public func value(at time: Double) -> Double {
        var value = target
        for term in terms { value += term.delta * term.left(at: time) }
        return value
    }

    /// Moves the model to `target`; a term carries the jump from the old model value (an additive animation from the
    /// old value minus the new one to zero). Terms in flight keep running.
    public mutating func add(to target: Double, curve: ListCurve, begin: Double, settle: Double) {
        let delta = self.target - target
        self.target = target
        add(delta: delta, curve: curve, begin: begin, settle: settle)
    }

    /// Adds a term that starts `delta` from the model and animates to it.
    public mutating func add(delta: Double, curve: ListCurve, begin: Double, settle: Double) {
        guard delta != 0, let duration = Self.duration(of: curve, settle: settle) else { return }
        terms.append(Term(delta: delta, begin: begin, curve: curve, duration: duration))
    }

    /// From `from` to `target` along `curve`, replacing every term in flight (a non-additive animation from the value
    /// presented, with no initial velocity).
    public mutating func restart(from: Double, to target: Double, curve: ListCurve, begin: Double, settle: Double) {
        self.target = target
        terms.removeAll()
        add(delta: from - target, curve: curve, begin: begin, settle: settle)
    }

    /// Jumps: the model is `value` and nothing animates.
    public mutating func set(_ value: Double) {
        target = value
        terms.removeAll()
    }

    /// Drops the terms that ended by `time`. Returns whether any still run.
    @discardableResult
    public mutating func prune(at time: Double) -> Bool {
        if terms.contains(where: { time - $0.begin >= $0.duration }) {
            terms.removeAll { time - $0.begin >= $0.duration }
        }
        return !terms.isEmpty
    }

    /// How long a term on `curve` runs: a spring until it settles within `settle`, a timing curve its duration. Nil: no
    /// motion (`.none`, or a zero duration).
    static func duration(of curve: ListCurve, settle: Double) -> Double? {
        switch curve {
        case let .spring(spring): return spring.settlingTime(within: settle)
        case let .timing(duration, _): return duration > 0 ? duration : nil
        case .none: return nil
        }
    }
}
