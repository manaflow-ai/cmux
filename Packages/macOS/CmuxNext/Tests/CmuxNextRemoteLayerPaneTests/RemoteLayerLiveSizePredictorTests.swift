@testable import CmuxNextRemoteLayerPane
import CmuxRemoteLayerWire
import Testing

/// With prediction on (`debug.remote_layer resize {live_predict: true}`), a step of a live resize that is not the last
/// before the vsync sends the size the pane will have at the vsync's last step, so the helper draws it a step early; the
/// last step before the vsync always sends the pane's own size, so the picture never trails the pane for it.
@MainActor @Suite(.serialized)
struct RemoteLayerLiveSizePredictorTests {
    static let period: UInt64 = 16_666_667
    static let step: UInt64 = 8_333_333

    /// The deadline cmux's frame must commit by for the next vsync, on a 60 Hz screen whose vsyncs are at 0, 16.7 ms...
    static func deadline(_ now: UInt64) -> UInt64 {
        RemoteLayerPaneFences.vsyncDeadline(now: now, last: 0, period: 1.0 / 60)
    }

    static func geometry(_ width: Double, _ height: Double = 300) -> RemoteLayerMessage.Geometry {
        .init(width: width, height: height, screenX: 10, screenY: 500 - height, scale: 2)
    }

    /// Drives `steps` resize steps two a refresh, the pane `widths(k)` wide at step k; returns what each step sent.
    static func drag(_ predictor: RemoteLayerLiveSizePredictor, steps: Int, from: Int = 0, start: UInt64 = 1_000_000,
                     sent: inout RemoteLayerMessage.Geometry?, width: (Int) -> Double) -> [(Int, RemoteLayerLiveSizePredictor.Plan?)] {
        var out: [(Int, RemoteLayerLiveSizePredictor.Plan?)] = []
        for k in from..<(from + steps) {
            let now = start + UInt64(k) * step
            let plan = predictor.plan(geometry(width(k)), sent: sent, now: now, deadline: deadline(now), period: period)
            if let plan { sent = plan.geometry }
            out.append((k, plan))
        }
        return out
    }

    @Test func aSteadyDragSendsTheVsyncsSizeAtItsFirstStepAndNothingAtItsLast() {
        let predictor = RemoteLayerLiveSizePredictor()
        predictor.predicts = true
        var sent: RemoteLayerMessage.Geometry?
        let width = { (k: Int) in 400 + 2 * Double(k) }
        let steps = Self.drag(predictor, steps: 40, sent: &sent, width: width)
        for (k, plan) in steps.dropFirst(3) {
            let now = 1_000_000 + UInt64(k) * Self.step
            let lastBeforeVsync = now + Self.step + predictor.commitMargin > Self.deadline(now)
            if lastBeforeVsync {
                // The step the prediction was for: the helper already has its size.
                #expect(plan == nil, "step \(k)")
            } else {
                #expect(plan?.geometry.width == width(k + 1), "step \(k)")
                #expect(plan?.ahead == 1)
                // Only the size is predicted: the top left stays the pane's.
                #expect(plan.map { $0.geometry.screenY + $0.geometry.height } == 500)
            }
        }
        #expect(predictor.hits >= 17)
        #expect(predictor.corrections == 0)
        #expect(predictor.expired == 0)
    }

    /// The drag slowed: the step the prediction was for came at another size, which goes at once.
    @Test func aStepThatMissesThePredictionSendsThePanesOwnSizeAtOnce() {
        let predictor = RemoteLayerLiveSizePredictor()
        predictor.predicts = true
        predictor.fencesCorrections = true
        var sent: RemoteLayerMessage.Geometry?
        let steps = Self.drag(predictor, steps: 6, sent: &sent) { 400 + 2 * Double($0) }
        // Step 4 predicted step 5 at 410; step 5 comes at 409.
        #expect(steps.last?.1 == nil)
        #expect(steps[4].1?.geometry.width == 410)
        let now = 1_000_000 + 6 * Self.step
        let plan = predictor.plan(Self.geometry(413), sent: sent, now: now, deadline: Self.deadline(now), period: Self.period)
        #expect(plan?.geometry.width != 413)  // step 6 is not the vsync's last: it predicts step 7
        let later = now + Self.step
        let correction = predictor.plan(Self.geometry(414), sent: plan?.geometry, now: later, deadline: Self.deadline(later), period: Self.period)
        #expect(correction?.geometry.width == 414)
        #expect(correction?.correction == true)
        #expect(predictor.corrections == 1)
    }

    /// The step a prediction was for never came before its vsync: the picture was ahead of the pane in that frame.
    @Test func aPredictionWhoseVsyncPassesWithoutItsStepExpires() {
        let predictor = RemoteLayerLiveSizePredictor()
        predictor.predicts = true
        var sent: RemoteLayerMessage.Geometry?
        _ = Self.drag(predictor, steps: 5, sent: &sent) { 400 + 2 * Double($0) }
        // Step 4 (34.3 ms) predicted 410 for the vsync at 50 ms; the next step comes after it, at 55 ms.
        #expect(sent?.width == 410)
        let now: UInt64 = 55_000_000
        let plan = predictor.plan(Self.geometry(412), sent: sent, now: now, deadline: Self.deadline(now), period: Self.period)
        #expect(predictor.expired == 1)
        #expect(plan != nil)
    }

    @Test func withoutASteadyDragThePanesOwnSizeGoes() {
        let predictor = RemoteLayerLiveSizePredictor()
        predictor.predicts = true
        var sent: RemoteLayerMessage.Geometry?
        // Two steps are no drag yet.
        let first = Self.drag(predictor, steps: 2, sent: &sent) { 400 + 2 * Double($0) }
        #expect(first.map { $0.1?.geometry.width } == [400, 402])
        // Steps 40 ms apart: no step interval to extrapolate by.
        let slow = RemoteLayerLiveSizePredictor()
        slow.predicts = true
        var slowSent: RemoteLayerMessage.Geometry?
        for k in 0..<6 {
            let now = UInt64(k) * 40_000_000 + 1_000_000
            let plan = slow.plan(Self.geometry(400 + 2 * Double(k)), sent: slowSent, now: now, deadline: Self.deadline(now), period: Self.period)
            #expect(plan?.geometry.width == 400 + 2 * Double(k))
            slowSent = plan?.geometry
        }
        #expect(slow.predictions == 0)
    }

    /// With a lead, a growing side is extrapolated past the vsync (the pane's edge clips the picture instead of showing
    /// the canvas beyond it while the helper is late); a shrinking one is not.
    @Test func aLeadExtrapolatesGrowingSidesOnly() {
        let predictor = RemoteLayerLiveSizePredictor()
        predictor.predicts = true
        predictor.lead = Self.period
        var sent: RemoteLayerMessage.Geometry?
        var plans: [RemoteLayerLiveSizePredictor.Plan] = []
        for k in 0..<8 {
            let now = 1_000_000 + UInt64(k) * Self.step
            // Wider by 2 a step, shorter by 2 a step.
            let geometry = Self.geometry(400 + 2 * Double(k), 300 - 2 * Double(k))
            if let plan = predictor.plan(geometry, sent: sent, now: now, deadline: Self.deadline(now), period: Self.period) {
                sent = plan.geometry
                plans.append(plan)
            }
            if k >= 3 {
                #expect(sent.map { $0.width >= 400 + 2 * Double(k) + 4 } == true, "step \(k)")
                #expect(sent.map { $0.height <= 300 - 2 * Double(k) } == true, "step \(k)")
            }
        }
        #expect(!plans.isEmpty)
    }

    /// With fenced hits, the step a prediction was for sends the same geometry again, to carry the fence for its commit.
    @Test func withFencedHitsAHitGoesAgain() {
        let predictor = RemoteLayerLiveSizePredictor()
        predictor.predicts = true
        predictor.fencesHits = true
        var sent: RemoteLayerMessage.Geometry?
        let steps = Self.drag(predictor, steps: 6, sent: &sent) { 400 + 2 * Double($0) }
        #expect(steps[2].1?.geometry.width == 406)
        #expect(steps[2].1?.hit == false)
        #expect(steps[3].1?.geometry.width == 406)
        #expect(steps[3].1?.hit == true)
        #expect(steps[5].1?.hit == true)
        #expect(predictor.hits == 2)
    }

    /// The person held still between steps with a predicted size at the helper: the pane's own goes, once.
    @Test func aPauseAfterAPredictionSendsThePanesOwnGeometry() {
        let predictor = RemoteLayerLiveSizePredictor()
        predictor.predicts = true
        var sent: RemoteLayerMessage.Geometry?
        _ = Self.drag(predictor, steps: 5, sent: &sent) { 400 + 2 * Double($0) }
        #expect(sent?.width == 410)
        let last: UInt64 = 1_000_000 + 4 * Self.step
        #expect(predictor.pauseCheck.map { $0 > last + 2 * Self.step } == true)
        #expect(predictor.pausedGeometry(now: last + 1_000_000) == nil)
        #expect(predictor.pausedGeometry(now: last + 20_000_000)?.width == 408)
        #expect(predictor.pauses == 1)
        #expect(predictor.pausedGeometry(now: last + 30_000_000) == nil)
        #expect(predictor.pauseCheck == nil)
    }

    @Test func theLogKeepsEntriesOnlyWhileOn() {
        let log = RemoteLayerResizeLog()
        log.add(["k": "step"])
        #expect(log.take().isEmpty)
        log.records = true
        log.add(["k": "step"])
        log.add(["k": "resized"])
        #expect(log.take().count == 2)
        #expect(log.take().isEmpty)
    }
}
