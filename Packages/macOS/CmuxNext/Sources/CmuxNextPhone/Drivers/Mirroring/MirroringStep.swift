public import Foundation

/// One step the helper posts to iPhone Mirroring, in window points (the helper's `perform` op reads
/// these as `{kind, ...}` objects; CmuxRemoteComputerUse `MirroringEventStep`).
public enum MirroringStep: Sendable, Hashable {
    case move(PhonePoint)
    case down(PhonePoint, clicks: Int)
    case drag(PhonePoint)
    case up(PhonePoint, clicks: Int)
    /// Holds still this long between two steps (the helper sleeps on its own queue).
    case pause(milliseconds: Int)
    case key(code: UInt16, flags: UInt64, text: String?)
    /// The menu item with this shortcut (pressed through accessibility, never by activating the app).
    case menu(key: String, flags: UInt64)

    var fields: [String: Any] {
        switch self {
        case .move(let at): ["kind": "move", "x": at.x, "y": at.y]
        case .down(let at, let clicks): ["kind": "down", "x": at.x, "y": at.y, "clicks": clicks]
        case .drag(let at): ["kind": "drag", "x": at.x, "y": at.y]
        case .up(let at, let clicks): ["kind": "up", "x": at.x, "y": at.y, "clicks": clicks]
        case .pause(let ms): ["kind": "pause", "ms": ms]
        case .key(let code, let flags, let text):
            ["kind": "key", "code": Int(code), "flags": flags, "text": text ?? NSNull()]
        case .menu(let key, let flags): ["kind": "menu", "key": key, "flags": flags]
        }
    }
}

/// Phone gestures as iPhone Mirroring steps: a press is a touch, a held press a long press, a moved press a
/// drag or swipe, keys go to the phone's keyboard, and Home / App Switcher / Spotlight are the app's View menu
/// commands (Command-1, -2, -3).
public struct MirroringGesturePlan: Sendable {
    public let geometry: MirroringGeometry

    public init(geometry: MirroringGeometry) { self.geometry = geometry }

    /// A press shorter than this is a tap on the phone.
    static let tapHold = 40
    /// Between the two presses of a double tap.
    static let doubleTapGap = 90
    /// A drag moves in steps this long, so the phone sees a moving finger rather than a jump.
    static let dragStep = 16

    public func tap(_ point: PhonePoint) throws -> [MirroringStep] {
        let at = try geometry.windowPoint(point)
        return [.move(at), .down(at, clicks: 1), .pause(milliseconds: Self.tapHold), .up(at, clicks: 1)]
    }

    public func doubleTap(_ point: PhonePoint) throws -> [MirroringStep] {
        let at = try geometry.windowPoint(point)
        return [.move(at), .down(at, clicks: 1), .pause(milliseconds: Self.tapHold), .up(at, clicks: 1),
                .pause(milliseconds: Self.doubleTapGap), .down(at, clicks: 2), .pause(milliseconds: Self.tapHold), .up(at, clicks: 2)]
    }

    public func longPress(_ point: PhonePoint, seconds: Double) throws -> [MirroringStep] {
        let at = try geometry.windowPoint(point)
        return [.move(at), .down(at, clicks: 1), .pause(milliseconds: Self.milliseconds(seconds)), .up(at, clicks: 1)]
    }

    /// A press at `from` held `hold` seconds (at most 5), moved to `to` over `seconds` (at most 10), released
    /// there. A swipe is a drag with no hold. The limits keep one request inside cmux Remote's 20 s answer time.
    public func drag(from: PhonePoint, to: PhonePoint, seconds: Double, hold: Double = 0) throws -> [MirroringStep] {
        let start = try geometry.windowPoint(from), end = try geometry.windowPoint(to)
        let total = max(Self.milliseconds(seconds), Self.dragStep)
        let count = max(2, min(120, total / Self.dragStep))
        var steps: [MirroringStep] = [.move(start), .down(start, clicks: 1)]
        if hold > 0 { steps.append(.pause(milliseconds: Self.milliseconds(min(hold, 5)))) }
        for index in 1...count {
            let t = Double(index) / Double(count)
            steps.append(.pause(milliseconds: total / count))
            // The last step is the target itself, not a rounded interpolation of it.
            steps.append(.drag(index == count ? end : PhonePoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)))
        }
        steps.append(.up(end, clicks: 1))
        return steps
    }

    /// `text` as one key per character: its US key code and shift, with the character attached.
    public static func text(_ text: String) -> [MirroringStep] {
        text.map { character in
            let key = MirroringKeys.key(for: character)
            let typed = character == "\n" || character == "\r" ? "\r" : String(character)
            return .key(code: key?.code ?? 0, flags: key?.shift == true ? MirroringKeys.shift : 0, text: typed)
        }
    }

    /// A named key (`phone.key`'s names) with modifiers, `count` times; nil for an unknown name or modifier.
    public static func key(_ name: String, modifiers: [String] = [], count: Int = 1) -> [MirroringStep]? {
        guard let code = MirroringKeys.named(name), let flags = MirroringKeys.flags(modifiers) else { return nil }
        return Array(repeating: .key(code: code, flags: flags, text: nil), count: max(1, min(count, 200)))
    }

    /// The View menu command for a button; nil for one iPhone Mirroring has no command for (lock, volume, Siri).
    public static func button(_ button: PhoneButton) -> [MirroringStep]? {
        switch button {
        case .home: [.menu(key: "1", flags: MirroringKeys.command)]
        case .appSwitch: [.menu(key: "2", flags: MirroringKeys.command)]
        case .lock, .volumeUp, .volumeDown, .siri, .back: nil
        }
    }

    /// Spotlight on the phone (View > Spotlight, Command-3).
    public static let spotlight: [MirroringStep] = [.menu(key: "3", flags: MirroringKeys.command)]

    static func milliseconds(_ seconds: Double) -> Int {
        guard seconds.isFinite, seconds > 0 else { return 0 }
        return Int((min(seconds, 10) * 1000).rounded())
    }
}
