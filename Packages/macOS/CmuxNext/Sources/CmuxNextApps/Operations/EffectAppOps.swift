public import AppKit
import CmuxNextCompat
import CmuxNextDesign
public import CoreGraphics
import Foundation

/// The `effect` family (`cmux.effect.*`, scope `effect:write`): short visual effects the app runs for
/// an extension, so a typing toy (power mode) can spark at the cursor and nudge the window without
/// drawing over a terminal itself or running anything per frame. The render server plays each one
/// (`CAEmitterLayer`, a `CAKeyframeAnimation`); its layer leaves when it ends, so an idle app holds
/// no layer, no timer and no frame callback. Nothing takes input and nothing reads the screen.
///
/// - `effect.sparks {terminal?, intensity?, color?, text?}`: a burst of sparks at the cursor of `terminal`
///   (a `term_…` id, as `terminal.input` names it; without it, the focused terminal of the front
///   window). Only a terminal a window shows draws them. `text` (1-12 characters, one line) draws a
///   value beside the cursor, such as a combo count, that rises and fades; each app has one value
///   per window, so the next call with `text` replaces it and a counter reads as one number. It
///   shares the sparks rate: a call the rate refuses does not change the value.
/// - `effect.shake {intensity?}`: nudges the front window's content (sidebar and title bar too)
///   a few points and back, about a quarter of a second, only while cmux is the active app.
///
/// `intensity` is 0 to 1 (default 0.5); `color` is `#RRGGBB`. Both answer `{shown, reason?}`:
/// `shown` false with `reason` `reduce_motion` (Reduce Motion, calm mode or the animation settings
/// off: no effect plays at all), `rate_limited` (sparks: 30 a second per app; shake: one at a time
/// and 4 a second for every app together), `not_visible` (no window shows the terminal) or `inactive` (cmux is
/// not the active app).
public nonisolated struct EffectAppOps: AppHostCapabilityHandler {
    /// Where an effect plays: a layer-backed view (the window's content view) and, for sparks, the
    /// cursor's center in that view's coordinates.
    public struct Target {
        public var host: NSView
        public var point: CGPoint
        public init(host: NSView, point: CGPoint) {
            self.host = host
            self.point = point
        }
    }

    /// The window content and cursor of `terminal` (nil: the focused terminal of the front window),
    /// or nil when no window shows it.
    public typealias SparksTarget = @MainActor @Sendable (_ terminal: String?) -> Target?
    /// The front window's content view while cmux is the active app, else nil.
    public typealias ShakeTarget = @MainActor @Sendable () -> NSView?
    /// Whether effects may play now: false under Reduce Motion, calm mode or the animation settings off.
    public typealias MotionAllows = @MainActor @Sendable () -> Bool

    let sparksTarget: SparksTarget
    let shakeTarget: ShakeTarget
    let motionAllows: MotionAllows
    let clock: @MainActor @Sendable () -> CFTimeInterval
    let governor: EffectGovernor

    /// `motionAllows` and `clock` are for tests (nil: the motion settings and the render server's time).
    public init(sparks: @escaping SparksTarget, shake: @escaping ShakeTarget,
                motionAllows: MotionAllows? = nil,
                clock: @escaping @MainActor @Sendable () -> CFTimeInterval = { CACurrentMediaTime() }) {
        sparksTarget = sparks
        shakeTarget = shake
        self.motionAllows = motionAllows ?? { !Motion.reduceMotion && Motion.appScenes.animatesLoops }
        self.clock = clock
        governor = EffectGovernor()
    }

    public var families: Set<String> { ["effect"] }

    public func handle(_ request: AppHostCapabilityRequest) async throws(AppHostCapabilityError) -> AppJSON {
        guard request.params == .null || request.params.objectValue != nil else {
            throw AppHostCapabilityError(code: "invalid_params", message: "\(request.op) takes an object")
        }
        let intensity = try Self.intensity(request)
        switch request.op {
        case "effect.sparks":
            let terminal = request.params["terminal"]?.stringValue
            if let terminal, !terminal.hasPrefix("term_") {
                throw AppHostCapabilityError(code: "invalid_params", message: "effect.sparks terminal is a term_… id")
            }
            let color = try Self.color(request)
            let text = try Self.text(request)
            let app = request.app
            return await play(.sparks, app: app) { @MainActor @Sendable () -> String? in
                guard let target = sparksTarget(terminal) else { return "not_visible" }
                let sparked = EffectRenderer.sparks(in: target.host, at: target.point, intensity: intensity, color: color)
                let labeled = text.map { EffectRenderer.label($0, in: target.host, at: target.point, color: color, app: app) } ?? false
                return sparked || labeled ? nil : "reduce_motion"
            }
        case "effect.shake":
            return await play(.shake, app: request.app) { @MainActor @Sendable () -> String? in
                guard let host = shakeTarget() else { return "inactive" }
                return EffectRenderer.shake(host, intensity: intensity)
            }
        default:
            throw .unsupported(request.op)
        }
    }

    /// Runs `show` unless Reduce Motion is on or the app's rate is used up; `show` answers why
    /// nothing played (nil: it played).
    @MainActor
    private func play(_ kind: EffectGovernor.Kind, app: String, show: @MainActor @Sendable () -> String?) -> AppJSON {
        guard motionAllows() else { return Self.answer("reduce_motion") }
        guard governor.admit(kind, app: app, now: clock()) else { return Self.answer("rate_limited") }
        return Self.answer(show())
    }

    static func answer(_ reason: String?) -> AppJSON {
        guard let reason else { return .object(["shown": .bool(true)]) }
        return .object(["shown": .bool(false), "reason": .string(reason)])
    }

    static func intensity(_ request: AppHostCapabilityRequest) throws(AppHostCapabilityError) -> CGFloat {
        guard let value = request.params["intensity"], value != .null else { return 0.5 }
        guard let number = value.numberValue, number.isFinite, (0...1).contains(number) else {
            throw AppHostCapabilityError(code: "invalid_params", message: "\(request.op) intensity is a number from 0 to 1")
        }
        return CGFloat(number)
    }

    /// The most characters `effect.sparks` `text` draws: a count or a short word, never a sentence.
    static let textLimit = 12

    /// The `text` to draw beside the cursor (1 to ``textLimit`` characters, no line or paragraph
    /// breaks and no control characters; emoji joiners are fine), or nil when the call names none.
    static func text(_ request: AppHostCapabilityRequest) throws(AppHostCapabilityError) -> String? {
        guard let value = request.params["text"], value != .null else { return nil }
        guard let text = value.stringValue, (1...textLimit).contains(text.count),
              !text.unicodeScalars.contains(where: { $0.properties.generalCategory == .control || CharacterSet.newlines.contains($0) }) else {
            throw AppHostCapabilityError(code: "invalid_params", message: "effect.sparks text is 1 to \(textLimit) characters on one line")
        }
        return text
    }

    /// The `#RRGGBB` color as 0xRRGGBB, or nil when the call names none.
    static func color(_ request: AppHostCapabilityRequest) throws(AppHostCapabilityError) -> UInt32? {
        guard let text = request.params["color"]?.stringValue else { return nil }
        guard text.count == 7, text.hasPrefix("#"), let rgb = UInt32(text.dropFirst(), radix: 16) else {
            throw AppHostCapabilityError(code: "invalid_params", message: "effect.sparks color is #RRGGBB")
        }
        return rgb
    }
}

/// A terminal a window shows, as the App lists it for `effect.sparks` (``EffectAppOps/target(_:among:)``).
public struct EffectShownTerminal {
    public var window: NSWindow
    /// The terminal's view.
    public var view: NSView
    /// It is the focused terminal of the front window.
    public var isFrontFocus: Bool
    /// Its `term_…` id, read only when a call names a terminal.
    public var terminal: () -> String?
    /// Its cursor in `view`'s coordinates, read only for the one that plays.
    public var cursor: () -> CGRect?

    public init(window: NSWindow, view: NSView, isFrontFocus: Bool, terminal: @escaping () -> String?, cursor: @escaping () -> CGRect?) {
        self.window = window
        self.view = view
        self.isFrontFocus = isFrontFocus
        self.terminal = terminal
        self.cursor = cursor
    }
}

extension EffectAppOps {
    /// Where sparks for `terminal` (nil: the front window's focused terminal) play among `shown`:
    /// the window content and the cursor of the first one a visible, unoccluded window shows, or nil
    /// (a background tab, a hidden or occluded window).
    @MainActor
    public static func target(_ terminal: String?, among shown: [EffectShownTerminal]) -> Target? {
        for row in shown {
            guard row.window.isVisible, row.window.occlusionState.contains(.visible),
                  terminal.map({ row.terminal() == $0 }) ?? row.isFrontFocus,
                  row.view.window === row.window, !row.view.isHiddenOrHasHiddenAncestor,
                  let cursor = row.cursor(), let content = row.window.contentView else { continue }
            return Target(host: content, point: content.convert(CGPoint(x: cursor.midX, y: cursor.midY), from: row.view))
        }
        return nil
    }

    /// Where a shake plays: `front`'s content while cmux is the active app and it is visible, so a
    /// shake never moves a window the person is not looking at.
    @MainActor
    public static func shakeHost(_ front: NSWindow?) -> NSView? {
        guard NSApp.isActive, let front, front.isVisible else { return nil }
        return front.contentView
    }
}

/// Rate limits of the effects: sparks at most 30 a second per app; a shake at most 4 a second for
/// every app together, so several installed apps never shake the window more often than one.
@MainActor
final class EffectGovernor: Sendable {
    enum Kind { case sparks, shake }

    nonisolated static let sparksInterval: CFTimeInterval = 1.0 / 30
    nonisolated static let shakeInterval: CFTimeInterval = 0.25

    private var last: [String: CFTimeInterval] = [:]

    nonisolated init() {}

    /// Whether `app` may play `kind` at `now`; records it when it may.
    func admit(_ kind: Kind, app: String, now: CFTimeInterval) -> Bool {
        let (key, interval) = switch kind {
        case .sparks: ("sparks:\(app)", Self.sparksInterval)
        case .shake: ("shake", Self.shakeInterval)
        }
        if let previous = last[key], now - previous < interval { return false }
        last[key] = now
        return true
    }
}

/// Plays the effects on the render server: one emitter per spark burst, one keyframe animation per
/// shake, each removed by its own completion.
@MainActor
enum EffectRenderer {
    static let shakeKey = "cmux.effect.shake"

    /// A spark burst centred on `point` of `host`; false when the motion settings stop bursts.
    static func sparks(in host: NSView, at point: CGPoint, intensity: CGFloat, color: UInt32?) -> Bool {
        guard let root = host.layer else { return false }
        let size = CGSize(width: 24, height: 24)
        let emitter = CAEmitterLayer()
        let colors = color.map { rgb in
            [CGColor(srgbRed: CGFloat((rgb >> 16) & 0xFF) / 255, green: CGFloat((rgb >> 8) & 0xFF) / 255, // colour-allow: the extension's own spark colour, not a theme colour
                     blue: CGFloat(rgb & 0xFF) / 255, alpha: 1)]
        } ?? AppSceneParticlesNSView.defaultColors(.embers)
        ParticlePresets.configure(emitter, preset: .sparkles, colors: colors, size: size, down: host.isFlipped ? 1 : -1, burst: true)
        // Fewer, slower and smaller sparks at a low intensity: a keystroke is not confetti.
        let scale = Float(0.25 + 0.75 * intensity)
        for cell in emitter.emitterCells ?? [] {
            cell.birthRate *= scale
            cell.velocity *= CGFloat(0.5 + 0.7 * intensity)
            cell.lifetime = 0.35 + 0.45 * Float(intensity)
            cell.scale *= CGFloat(0.6 + 0.4 * intensity)
        }
        guard let burst = Motion.appScenes.sceneBurstAnimation(lifetime: AppSceneParticlesNSView.longestLife(emitter.emitterCells ?? [])) else {
            return false
        }
        emitter.birthRate = 0
        emitter.beginTime = CACurrentMediaTime()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        emitter.frame = CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2, width: size.width, height: size.height)
        emitter.zPosition = 1_000
        root.addSublayer(emitter)
        CATransaction.setMainCompletion { [weak emitter] in emitter?.removeFromSuperlayer() }
        emitter.add(burst, forKey: "effect.sparks")
        CATransaction.commit()
        return true
    }

    /// The layer name of `app`'s value beside the cursor (`effect.sparks` `text`).
    static func labelName(_ app: String) -> String { "cmux.effect.label.\(app)" }
    private static let labelEnd = "cmux.effect.label.end"
    private static let labelGeneration = "cmux.effect.label.generation"
    static let labelFontSize: CGFloat = 13

    /// Draws `text` beside the cursor at `point` of `host` (above and to the right, clear of the
    /// typed text) and starts its rise and fade (``MotionGate/effectValueAnimation(rise:)``). `app`
    /// has one value per host: a later call sets the text of the same layer and starts its fade
    /// again, so a counter never stacks copies. The layer leaves when the newest fade has run its
    /// length; a fade a newer call replaced ends early and leaves it. False when `host` has no layer
    /// or the motion settings stop it.
    static func label(_ text: String, in host: NSView, at point: CGPoint, color: UInt32?, app: String) -> Bool {
        let up: CGFloat = host.isFlipped ? -1 : 1
        guard let root = host.layer, let life = Motion.appScenes.effectValueAnimation(rise: 10 * up) else { return false }
        let name = labelName(app)
        let layer: CATextLayer
        if let existing = root.sublayers?.first(where: { $0.name == name }) as? CATextLayer {
            layer = existing
        } else {
            layer = CATextLayer()
            layer.name = name
            layer.alignmentMode = .left
            layer.zPosition = 1_001
            layer.shadowOpacity = 0.6
            layer.shadowRadius = 2
            layer.shadowOffset = .zero
            root.addSublayer(layer)
        }
        let font = NSFont.monospacedDigitSystemFont(ofSize: labelFontSize, weight: .heavy)
        let fill = color.map { rgb in
            CGColor(srgbRed: CGFloat((rgb >> 16) & 0xFF) / 255, green: CGFloat((rgb >> 8) & 0xFF) / 255, // colour-allow: the extension's own value colour, not a theme colour
                    blue: CGFloat(rgb & 0xFF) / 255, alpha: 1)
        } ?? AppSceneParticlesNSView.defaultColors(.embers).first
        let size = (text as NSString).size(withAttributes: [.font: font])
        let end = CACurrentMediaTime() + life.duration
        let generation = ((layer.value(forKey: labelGeneration) as? Int) ?? 0) + 1

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.string = text
        layer.font = font
        layer.fontSize = labelFontSize
        layer.foregroundColor = fill
        layer.contentsScale = host.window?.backingScaleFactor ?? root.contentsScale
        let width = ceil(size.width) + 2, height = ceil(size.height)
        layer.frame = CGRect(x: point.x + 6, y: up > 0 ? point.y + 4 : point.y - 4 - height, width: width, height: height)
        layer.opacity = 0
        layer.setValue(end, forKey: labelEnd)
        layer.setValue(generation, forKey: labelGeneration)
        layer.removeAnimation(forKey: "effect.label")
        // Only the newest fade removes the layer, and only once it has run: a replaced fade ends
        // early, and so does a commit with no render server behind it (a host outside any window).
        CATransaction.setMainCompletion { [weak layer] in
            guard let layer, layer.value(forKey: labelGeneration) as? Int == generation,
                  let last = layer.value(forKey: labelEnd) as? CFTimeInterval,
                  CACurrentMediaTime() >= last - 0.05 else { return }
            layer.removeFromSuperlayer()
        }
        layer.add(life, forKey: "effect.label")
        CATransaction.commit()
        return true
    }

    /// Nudges `host`'s layer left and right and back; answers why it did not (nil: it played).
    static func shake(_ host: NSView, intensity: CGFloat) -> String? {
        guard let layer = host.layer else { return "not_visible" }
        // One at a time: a shake asked for while one plays is refused, never stacked.
        if layer.animation(forKey: shakeKey) != nil { return "rate_limited" }
        guard let shake = Motion.appScenes.shakeAnimation(amplitude: 2 + 6 * intensity) else { return "reduce_motion" }
        layer.add(shake, forKey: shakeKey)
        return nil
    }
}
