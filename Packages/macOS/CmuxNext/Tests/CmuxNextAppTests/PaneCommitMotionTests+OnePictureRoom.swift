import AppKit
@testable import CmuxNextLayout
import QuartzCore
import Testing

/// `PaneCommitMotionTests`, what the one-picture oracle reads of a pane that the motion hides or that has no room. A
/// pane whose layer an opacity step of the motion hides at a moment (a gate that holds a pane back until it has room)
/// draws nothing then. A pane that shows with a size below zero is a fault of its own: a frame with a size below zero
/// is no frame, and the oracle does not turn its rect around to a size above zero.
extension PaneCommitMotionTests {
    /// How far below zero a width or height may be and draw nothing with no fault: rounding to the pixel grid.
    static let roomSlack: CGFloat = 0.5

    /// The opacity that `layer` shows at `mix`: its own, and each opacity animation on it at its act's time from `mix`
    /// (an act not named: at its start). An additive one adds to it (a gate's step adds -1); another one replaces it. A
    /// step has the value of the last key time that it has passed. An animation ends at its duration (0: Core
    /// Animation's 0.25 s), unless it holds its end. The test's reading of the layer's animations, not the product's rule.
    static func opacity(of layer: CALayer, at mix: [String: Double]) -> Float {
        var value = layer.opacity
        for key in layer.animationKeys() ?? [] {
            guard let animation = layer.animation(forKey: key) as? CAPropertyAnimation, animation.keyPath == "opacity" else { continue }
            let duration = animation.duration > 0 ? animation.duration : 0.25
            let holds = !animation.isRemovedOnCompletion && (animation.fillMode == .forwards || animation.fillMode == .both)
            var time = act(of: key).flatMap { mix[$0] } ?? 0
            if time >= duration {
                guard holds else { continue }
                time = duration
            }
            let step: Float
            if let steps = animation as? CAKeyframeAnimation, let values = steps.values as? [NSNumber], let times = steps.keyTimes, !values.isEmpty {
                let index = times.lastIndex { $0.doubleValue <= time / duration } ?? 0
                step = values[min(index, values.count - 1)].floatValue
            } else if let basic = animation as? CABasicAnimation, let from = basic.fromValue as? NSNumber, let to = basic.toValue as? NSNumber {
                step = from.floatValue + (to.floatValue - from.floatValue) * Float(progress(of: basic, at: time))
            } else {
                continue
            }
            value = animation.isAdditive ? value + step : step
        }
        return value
    }

    /// What each pane of `screen` draws at `mix` (``drawn(_:at:)``). A pane that the motion hides then draws nothing. A
    /// pane that shows with a width or height below zero (past ``roomSlack``) is in `roomless`, with its rect as its
    /// layer's numbers give it, and draws nothing in `drawing`. A size from there to zero draws nothing.
    static func picture(on screen: ScreenContentView, at mix: [String: Double])
        -> (drawing: [PaneID: (rect: CGRect, holes: [CGRect])], roomless: [PaneID: CGRect]) {
        var drawing: [PaneID: (rect: CGRect, holes: [CGRect])] = [:], roomless: [PaneID: CGRect] = [:]
        for (pane, host) in hosts(of: screen) {
            let at = drawn(host, at: mix)
            guard at.shows, !at.rect.isNull else { continue }
            if at.rect.size.width < -roomSlack || at.rect.size.height < -roomSlack {
                roomless[pane] = at.rect
            } else if at.rect.size.width > 0, at.rect.size.height > 0 {
                drawing[pane] = (at.rect, at.holes)
            }
        }
        return (drawing, roomless)
    }

    /// Each moment of the motion on `screen` (``moments(on:ahead:)``) at which a pane shows with less than no room, with
    /// those panes and their rects.
    static func roomless(on screen: ScreenContentView, ahead: [Double] = []) -> [(moment: [String: Double], panes: [PaneID: CGRect])] {
        moments(on: screen, ahead: ahead).compactMap { moment in
            let panes = picture(on: screen, at: moment).roomless
            return panes.isEmpty ? nil : (moment: moment, panes: panes)
        }
    }

    /// The oracle's own proof for a gate: with the gate taken away from `pane`'s layer (the opacity steps that hold it
    /// back until it has room), the oracle reads that pane with less than no room at a moment. Else it could not see a
    /// pane that shows with less than no room. Puts the gate back.
    static func expectNoRoomWithoutTheGate(of pane: PaneID, on screen: ScreenContentView, _ name: String, ahead: [Double],
                                           sourceLocation: SourceLocation = #_sourceLocation) {
        guard let layer = hosts(of: screen)[pane]?.layer else {
            Issue.record("SETUP: \(name): \(pane.rawValue) does not show", sourceLocation: sourceLocation)
            return
        }
        let gates = (layer.animationKeys() ?? []).filter { $0.hasSuffix(".follow") || $0.hasSuffix(".room") }
            .compactMap { key in layer.animation(forKey: key).map { (key: key, gate: $0) } }
        #expect(!gates.isEmpty, "SETUP: \(name): no gate holds \(pane.rawValue) back", sourceLocation: sourceLocation)
        for entry in gates { layer.removeAnimation(forKey: entry.key) }
        let faults = roomless(on: screen, ahead: ahead).filter { $0.panes[pane] != nil }
        for entry in gates { layer.add(entry.gate, forKey: entry.key) }
        #expect(!faults.isEmpty, "\(name): with the gate of \(pane.rawValue) taken away the oracle reads it with room at each moment: it can not see a pane that shows with less than no room",
                sourceLocation: sourceLocation)
    }
}
