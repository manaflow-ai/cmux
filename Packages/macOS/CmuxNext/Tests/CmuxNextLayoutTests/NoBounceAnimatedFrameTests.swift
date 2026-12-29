import CmuxNextDesignTokens
import CmuxNextLayout
import CoreGraphics
import Testing

/// No-bounce and rest-geometry tests for ``AnimatedFrame``, moved alongside ``AnimatedFrame`` in `CmuxNextLayout`.
@MainActor @Suite struct NoBounceAnimatedFrameTests {
    /// 1e-6 of the 200 pt travel.
    static let allowed: CGFloat = 200 * 1e-6

    nonisolated struct Case: Sendable, CustomTestStringConvertible {
        let name: String
        let spring: SpringParameters
        var testDescription: String { name }
    }

    /// Every spring configuration the app can produce.
    nonisolated static let cases: [Case] = {
        var out: [Case] = []
        for speed in MotionSpeed.allCases {
            let policy = MotionPolicy(speed: speed, reduceMotion: false)
            for token in MotionSpring.allCases {
                out.append(Case(name: "\(token.rawValue) at speed \(speed.rawValue)", spring: policy.spring(token)))
            }
        }
        out.append(Case(name: "the fallback of a token with no default", spring: MotionTunables.fallbackSpring))
        let lowest = TunableKind.spring.clamp(.spring(SpringParameters(response: 0.2, dampingFraction: 0)))
        if case .spring(let spring)? = lowest {
            out.append(Case(name: "a Debug Settings override at the lowest damping", spring: spring))
        }
        return out
    }()

    /// A rect's far edge is x plus width, two springs: no edge passes its place, also when a
    /// caller wrote a velocity into one of them, or when they are not in step.
    @Test(arguments: cases)
    func noEdgeOfAFramePassesItsPlace(_ item: Case) {
        let omega = CGFloat(item.spring.omega)
        var fling = AnimatedFrame(CGRect(x: 0, y: 0, width: 100, height: 100))
        fling.setTarget(CGRect(x: 60, y: 40, width: 160, height: 120))
        fling.x.velocity = 5000
        fling.width.velocity = 5000
        fling.y.velocity = -5000
        fling.height.velocity = 9000
        // The far edge rests on its place and the two springs under it are not in step.
        var split = AnimatedFrame(CGRect(x: 40, y: 0, width: 110, height: 100))
        split.setTarget(CGRect(x: 50, y: 0, width: 100, height: 100))
        split.x.velocity = omega * 10
        // `advance` rests each spring by itself, once it is within a quarter point and slow: two
        // springs under one edge may rest a frame apart, so a path that rests by itself may be a rest
        // snap (a quarter point at most) off, and the frame whose far edge must not move at all steps
        // unsettled only (as the panes of a split do, `advanceUnsettled`).
        for (name, start, modes) in [("a flung frame", fling, [false, true]), ("a frame whose far edge rests", split, [true])] {
            for unsettled in modes {
                var frame = start
                let target = frame.targetRect
                let targets = [target.minX, target.maxX, target.minY, target.maxY]
                let from = [frame.rect.minX, frame.rect.maxX, frame.rect.minY, frame.rect.maxY]
                var past: CGFloat = 0, away: CGFloat = 0
                for _ in 0..<360 {
                    if unsettled {
                        _ = frame.advanceUnsettled(1.0 / 120, parameters: item.spring)
                    } else {
                        _ = frame.advance(1.0 / 120, parameters: item.spring)
                    }
                    let now = [frame.rect.minX, frame.rect.maxX, frame.rect.minY, frame.rect.maxY]
                    for edge in 0..<4 {
                        let direction: CGFloat = targets[edge] >= from[edge] ? 1 : -1
                        past = max(past, (now[edge] - targets[edge]) * direction)
                        away = max(away, (from[edge] - now[edge]) * direction)
                    }
                }
                let allowed = unsettled ? Self.allowed : 0.25
                #expect(past <= allowed, "\(item.name): an edge of \(name) passes its place by \(past) pt")
                #expect(away <= allowed, "\(item.name): an edge of \(name) moves \(away) pt away from its place")
            }
        }
    }

    @Test func geometryRestIncludesTheFarEdge() {
        var frame = AnimatedFrame(CGRect(x: 100, y: 100, width: 200, height: 200))
        frame.x.value -= 0.1875
        frame.width.value -= 0.1875
        #expect(!frame.geometryNearRest, "the right edge has 0.375 pt left, although both components are within 0.25 pt")
        frame.snapGeometry()
        frame.y.velocity = 1.5
        frame.height.velocity = 1.5
        #expect(!frame.geometryNearRest, "the bottom edge still moves at 3 pt/s")
        frame.snapGeometry()
        frame.x.value += 0.125
        frame.width.value += 0.125
        frame.x.velocity = 1
        frame.width.velocity = 1
        #expect(frame.geometryNearRest, "the exact distance and velocity limits are inclusive")
        frame.snapGeometry()
        #expect(frame.geometryNearRest)
    }

    @Test func geometryRestMatchesActualEdgesAndSizes() {
        let offsets: [CGFloat] = [-0.5, -0.25, -0.1875, -0.125, 0, 0.125, 0.1875, 0.25, 0.5]
        let velocities: [CGFloat] = [-4, -2, -1.5, -1, 0, 1, 1.5, 2, 4]
        let positions = offsets.flatMap { start in offsets.map { (start, $0) } }
        let speeds = velocities.flatMap { start in velocities.map { (start, $0) } }
        var mismatches = 0
        var cases = 0
        for vertical in [false, true] {
            for (near, extent) in positions {
                for (nearVelocity, extentVelocity) in speeds {
                    var frame = AnimatedFrame(CGRect(x: 100, y: 100, width: 200, height: 200))
                    if vertical {
                        frame.y.value += near
                        frame.height.value += extent
                        frame.y.velocity = nearVelocity
                        frame.height.velocity = extentVelocity
                    } else {
                        frame.x.value += near
                        frame.width.value += extent
                        frame.x.velocity = nearVelocity
                        frame.width.velocity = extentVelocity
                    }
                    let actual = frame.rect, target = frame.targetRect
                    let distances = [actual.minX - target.minX, actual.maxX - target.maxX,
                                     actual.minY - target.minY, actual.maxY - target.maxY,
                                     actual.width - target.width, actual.height - target.height]
                    let edgeSpeeds = [frame.x.velocity, frame.x.velocity + frame.width.velocity,
                                      frame.y.velocity, frame.y.velocity + frame.height.velocity,
                                      frame.width.velocity, frame.height.velocity]
                    let expected = distances.allSatisfy { abs($0) <= 0.25 }
                        && edgeSpeeds.allSatisfy { abs($0) <= 2 }
                    if frame.geometryNearRest != expected { mismatches += 1 }
                    cases += 1
                }
            }
        }
        #expect(cases == 13_122)
        #expect(mismatches == 0, "settling must obey both edge and extent limits")
    }
}
