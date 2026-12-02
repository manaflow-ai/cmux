import QuartzCore
public import CmuxNextDesignTokens

/// The agent working mark (WORKING-AND-LOADING-INDICATORS): three dots in a
/// row, drawn by one `CAReplicatorLayer` around one dot, so it costs one
/// sublayer like the other glyphs. The wave is one opacity animation on the
/// dot; the replicator delays each copy by a third of the cycle, so the
/// render server runs the whole wave with no timer and no wakeup. Still
/// (Reduce Motion, hidden, occluded), the three dots stay at full strength.
/// The `bars` glyph (a status icon set's working mark) is the same
/// replicator around one short rounded bar.
extension StatusIndicatorLayer {
    static let dotsCount = 3

    func buildDots(in rect: CGRect, bars: Bool = false) {
        let replicator = dotsLayer ?? {
            let replicator = CAReplicatorLayer()
            replicator.actions = Self.noActions
            let dot = CAShapeLayer()
            dot.actions = Self.noActions
            dot.lineWidth = 0
            replicator.addSublayer(dot)
            layer.addSublayer(replicator)
            dotsLayer = replicator
            return replicator
        }()
        if replicator.frame != rect { replicator.frame = rect }
        let element = StatusGlyphGeometry.repeatedElement(in: rect.size, bars: bars)
        replicator.instanceCount = Self.dotsCount
        replicator.instanceTransform = CATransform3DMakeTranslation(element.step, 0, 0)
        guard let dot = replicator.sublayers?.first as? CAShapeLayer else { return }
        dot.contentsScale = contentsScale
        dot.frame = element.frame
        dot.path = StatusGlyphGeometry.repeatedElementPath(element.frame, bars: bars)
    }

    func removeDots() {
        dotsLayer?.removeFromSuperlayer()
        dotsLayer = nil
    }

    /// The pulse on the first dot; the copies follow a third of a cycle
    /// apart. Nil when loops are stopped (`Motion.period`).
    func waveAnimation() -> CAAnimation? {
        guard let pulse = pulseAnimation() else { return nil }
        dotsLayer?.instanceDelay = pulse.duration * (pulse.autoreverses ? 2 : 1) / Double(Self.dotsCount)
        return pulse
    }

    /// The pulse `appearance.statusIndicator.pulse` asks for: the eased fade to `pulseLow`, or the
    /// look's stepped one (``MotionGate/steppedPulseAnimation()``). Nil when loops are stopped.
    func pulseAnimation() -> CAAnimation? {
        switch config.settings.pulse {
        case .smooth: Motion.indicators.pulseAnimation(low: Float(config.pulseLow))
        case .stepped: Motion.indicators.steppedPulseAnimation()
        }
    }
}
