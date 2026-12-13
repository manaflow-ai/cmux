/// Turns a tap or a swipe in device points into paced ``PhoneTouch`` events
/// (`cmux-phone-core`'s ops `tap` and `swipe`).
struct PhoneGesture {
    /// The screen size in points the touches are normalized against.
    let screen: PhonePoint

    private struct Touch: Decodable {
        let phase: String
        let x: Double
        let y: Double
        let offsetMicros: Int64

        enum CodingKeys: String, CodingKey {
            case phase, x, y
            case offsetMicros = "offset_micros"
        }

        var touch: PhoneTouch {
            let phase: PhoneTouch.Phase = switch phase {
            case "began": .began
            case "moved": .moved
            default: .ended
            }
            return PhoneTouch(phase: phase, x: x, y: y, offset: .microseconds(offsetMicros))
        }
    }

    /// Down, then up 50 ms later (shorter reads as no touch to some UIKit controls).
    func tap(_ point: PhonePoint) throws -> [PhoneTouch] {
        try touches("tap", ["screen": [screen.x, screen.y], "point": [point.x, point.y]])
    }

    /// Down at `from`, one move per 16 ms frame, up at `to` after `seconds`.
    func swipe(from: PhonePoint, to: PhonePoint, seconds: Double) throws -> [PhoneTouch] {
        try touches("swipe", ["screen": [screen.x, screen.y], "from": [from.x, from.y], "to": [to.x, to.y], "seconds": seconds])
    }

    /// Two taps at `point` (`cmux-phone-core`'s `double_tap`).
    func doubleTap(_ point: PhonePoint) throws -> [PhoneTouch] {
        try newer("double_tap", ["screen": [screen.x, screen.y], "point": [point.x, point.y]]) {
            // An older cmux-phone-core: the second tap starts 150 ms after the first (inside iOS's double-tap
            // interval, apart enough that each reads as its own touch).
            let one = try tap(point)
            return one + one.map { PhoneTouch(phase: $0.phase, x: $0.x, y: $0.y, offset: $0.offset + .milliseconds(150)) }
        }
    }

    /// Down at `point`, up after `seconds` (`cmux-phone-core`'s `long_press`).
    func longPress(_ point: PhonePoint, seconds: Double) throws -> [PhoneTouch] {
        try newer("long_press", ["screen": [screen.x, screen.y], "point": [point.x, point.y], "seconds": seconds]) {
            let hold = Duration.milliseconds(Int64((max(seconds, 0.05) * 1000).rounded()))
            return try tap(point).map { $0.phase == .ended ? PhoneTouch(phase: .ended, x: $0.x, y: $0.y, offset: hold) : $0 }
        }
    }

    /// Down at `from`, still for `hold` seconds (the press that picks an item up), moved to `to` over `seconds`,
    /// then up (`cmux-phone-core`'s `drag`).
    func drag(from: PhonePoint, to: PhonePoint, seconds: Double, hold: Double) throws -> [PhoneTouch] {
        try newer("drag", ["screen": [screen.x, screen.y], "from": [from.x, from.y], "to": [to.x, to.y],
                           "seconds": seconds, "hold": hold]) {
            let swipe = try swipe(from: from, to: to, seconds: seconds)
            guard hold > 0, let first = swipe.first else { return swipe }
            let delay = Duration.milliseconds(Int64((hold * 1000).rounded()))
            let still = PhoneTouch(phase: .moved, x: first.x, y: first.y, offset: delay)
            return [first, still] + swipe.dropFirst().map { PhoneTouch(phase: $0.phase, x: $0.x, y: $0.y, offset: $0.offset + delay) }
        }
    }

    /// The touches of a gesture op the linked `cmux-phone-core` may predate: its answer, else `older` (made from
    /// taps and swipes) when it does not know the op. A point off the screen throws either way.
    private func newer(_ op: String, _ fields: [String: Any], older: () throws -> [PhoneTouch]) throws -> [PhoneTouch] {
        do {
            return try PhoneRules.decode([Touch].self, "touches", op, fields, what: "the touches").map(\.touch)
        } catch is PhoneRules.Refusal {
            throw PhoneError.outsideScreen
        } catch {
            return try older()
        }
    }

    private func touches(_ op: String, _ fields: [String: Any]) throws -> [PhoneTouch] {
        do {
            return try PhoneRules.decode([Touch].self, "touches", op, fields, what: "the touches").map(\.touch)
        } catch {
            throw PhoneError.outsideScreen
        }
    }
}
