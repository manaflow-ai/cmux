import CmuxAgentCursor
import CmuxNextAgentCursor
@testable import CmuxNextApp
import CmuxNextDesign
import CoreGraphics
import QuartzCore
import Testing

/// An in-app agent cursor hides 10 s after its agent's last action, as the
/// cmux-cua screen cursor does (cx-ujus, agent-cursor.md idle hide): one
/// opacity animation with a begin time, armed again by every action.
@MainActor
struct AgentCursorIdleHideTests {
    @Test func aCursorFadesTenSecondsAfterItsLastAction() throws {
        let host = AgentCursorLayerHost(hostLayer: CALayer(), motion: AgentCursorWiring.motionPolicy)
        host.apply(.place(session: "s", point: CGPoint(x: 10, y: 10)))
        let root = try #require(host.cursorLayer(for: "s")).root
        let fade = try #require(root.animation(forKey: "agentCursor.idleHide") as? CABasicAnimation)
        #expect((fade.toValue as? NSNumber)?.doubleValue == 0)
        #expect(fade.isRemovedOnCompletion == false, "the cursor stays hidden after the fade")
        let delay = fade.beginTime - root.convertTime(CACurrentMediaTime(), from: nil)
        #expect(delay > 9 && delay <= AgentCursorLayerHost.idleHideDelay)

        host.apply(.indicate(session: "s", anchor: .zero))
        let again = try #require(root.animation(forKey: "agentCursor.idleHide") as? CABasicAnimation)
        #expect(again.beginTime >= fade.beginTime, "a new action restarts the wait")
    }

    /// Its fade takes the motion settings (cx-yt7ya): a literal 0.3 s ran at every animation speed
    /// and past the Reduce Motion ceiling.
    @Test func theIdleFadeKeepsToReduceMotionsCeiling() throws {
        let host = AgentCursorLayerHost(hostLayer: CALayer(), motion: AgentCursorWiring.motionPolicy)
        // Synchronous: the override is process-wide.
        let (duration, ceiling) = try { () throws -> (CFTimeInterval, TimeInterval) in
            Motion.reduceMotionOverride = true
            defer { Motion.reduceMotionOverride = nil }
            host.apply(.place(session: "s", point: CGPoint(x: 10, y: 10)))
            let root = try #require(host.cursorLayer(for: "s")).root
            let fade = try #require(root.animation(forKey: "agentCursor.idleHide") as? CABasicAnimation)
            return (fade.duration, Motion.cursor.duration(.crossfade))
        }()
        #expect(duration <= ceiling)
    }

    /// A visible page at the overlay's origin, zoom 1.
    final class Page: AgentCursorTargetResolving {
        func placement(forTarget _: String) -> AgentCursorPlacement {
            let page = CGRect(x: 0, y: 0, width: 800, height: 600)
            return .visible(content: page, clip: page, zoom: 1, magnification: 1)
        }
    }

    final class Recording: AgentCursorLayerHosting {
        var commands: [AgentCursorCommand] = []
        func apply(_ command: AgentCursorCommand) { commands.append(command) }
    }

    /// The agent's next input of `kind`, landing at (100, 100) where its last one did: a pointer
    /// input by its point, a type or key by its measured field.
    static func input(_ kind: String, seq: UInt64) -> AutomationInputEvent {
        let field = AutomationInputEvent.Rect(x: 90, y: 90, w: 20, h: 20)
        let at = AutomationInputEvent.Point(x: 100, y: 100)
        let tMs = Double(seq) * 15_000
        switch kind {
        case "type", "key":
            return AutomationInputEvent(sessionID: "s", targetID: "T", seq: seq, kind: kind == "type" ? .type : .key,
                                        space: .viewport, point: nil, rect: field, tMs: tMs)
        case "scroll":
            return AutomationInputEvent(sessionID: "s", targetID: "T", seq: seq, kind: .scroll, space: .viewport,
                                        point: at, to: .init(x: 0, y: 480), tMs: tMs)
        default:
            let kinds: [String: AutomationInputEvent.Kind] = ["move": .move, "click": .click,
                                                              "double_click": .doubleClick, "right_click": .rightClick]
            return AutomationInputEvent(sessionID: "s", targetID: "T", seq: seq, kind: kinds[kind] ?? .click,
                                        space: .viewport, point: at, tMs: tMs)
        }
    }

    /// An agent that clicks a button, thinks for more than 10 s (its cursor fades), then acts on
    /// the same spot again (the same button, the field it just clicked): the cursor shows again and
    /// its idle wait restarts. Before, only travel re-armed the idle hide, so an input with no
    /// travel drew nothing, its click ripple included, on a cursor held at opacity 0.
    @Test(arguments: ["click", "double_click", "right_click", "move", "scroll", "type", "key"])
    func anInputWhereTheFadedCursorRestsShowsItAgain(kind: String) throws {
        let host = AgentCursorLayerHost(hostLayer: CALayer(), motion: AgentCursorWiring.motionPolicy)
        let model = AgentCursorOverlayModel(resolver: Page(), host: host, animatesMovement: { true })
        model.render(Self.input("click", seq: 0))
        let root = try #require(host.cursorLayer(for: "s")).root
        // The agent went idle: its fade ran out long ago and holds the cursor hidden.
        root.add(Motion.cursor.scheduledFade(.cursorHide, "opacity", from: 1, to: 0, after: -60, on: root),
                 forKey: "agentCursor.idleHide")

        model.render(Self.input(kind, seq: 1))

        let fade = try #require(root.animation(forKey: "agentCursor.idleHide") as? CABasicAnimation)
        let wait = fade.beginTime - root.convertTime(CACurrentMediaTime(), from: nil)
        #expect(wait > 9, "\(kind) at the cursor's point left it faded (the fade began \(-wait) s ago)")
        #expect(!root.isHidden)
    }

    /// The model says so: an input with no travel touches the cursor before its click ripple.
    @Test func aSecondClickOnOneSpotTouchesTheCursorBeforeItsRipple() {
        let host = Recording()
        let model = AgentCursorOverlayModel(resolver: Page(), host: host, animatesMovement: { true })
        model.render(Self.input("click", seq: 0))
        host.commands = []
        model.render(Self.input("click", seq: 1))
        let touched = host.commands.firstIndex(of: .touch(session: "s"))
        let rippled = host.commands.firstIndex(of: .pulse(session: "s"))
        #expect(touched != nil && rippled != nil && touched! < rippled!, "\(host.commands)")
    }
}
