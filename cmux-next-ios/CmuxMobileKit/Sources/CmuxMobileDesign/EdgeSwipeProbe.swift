// DEBUG and Demo builds only: never compiled into Production.
#if os(iOS) && DEBUG
import UIKit

/// DEBUG (`-cmux-edge-probe`): what a drag on a workspace page did, read by
/// WorkspaceEdgeBackSwipeUITests as one accessibility element in the window (`edge.probe`):
/// how many sideways wheel events the streamed browser sent its Mac, how many touches the
/// streamed simulator sent, how far a full-screen terminal app is panned sideways, and how many
/// back swipes began. Each read is a snapshot the test compares before and after a drag.
@MainActor
public enum EdgeSwipeProbe {
    public static let enabled = CommandLine.arguments.contains("-cmux-edge-probe")

    /// DIAG: appends `token` to the `name` list (the last 40), stamped with the uptime.
    public static func note(_ name: String, _ token: String) {
        guard enabled else { return }
        var list = (values[name] ?? "").split(separator: "/").map(String.init)
        let stamp = String(Int(ProcessInfo.processInfo.systemUptime * 10) % 100000)
        list.append(stamp + ":" + token)
        if list.count > 40 { list.removeFirst(list.count - 40) }
        set(name, list.joined(separator: "/"))
    }

    private static var counts: [String: Int] = [:]
    private static var values: [String: String] = [:]

    /// One more of `name` (a wheel event with sideways travel, a simulator touch down).
    public static func count(_ name: String) {
        guard enabled else { return }
        counts[name, default: 0] += 1
        refresh()
    }

    /// The latest `value` of `name` (a terminal app's sideways pan).
    public static func set(_ name: String, _ value: String) {
        guard enabled, values[name] != value else { return }
        values[name] = value
        refresh()
    }

    /// The probe's line: `name=value` pairs, sorted.
    static var line: String {
        let all = counts.mapValues(String.init).merging(values) { _, value in value }
        return all.keys.sorted().map { "\($0)=\(all[$0] ?? "")" }.joined(separator: " ")
    }

    private static func refresh() {
        let window = UIApplication.shared.connectedScenes.lazy
            .compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
        install(in: window)
        probe?.accessibilityValue = line
    }

    private static weak var probe: UIView?

    /// Counts the back swipes `recognizer` begins (`popBegan`), once per recognizer.
    public static func watch(_ recognizer: UIGestureRecognizer) {
        guard enabled, !watched.contains(where: { $0 === recognizer }) else { return }
        watched.append(recognizer)
        recognizer.addTarget(PopWatcher.shared, action: #selector(PopWatcher.changed(_:)))
    }

    private static var watched: [UIGestureRecognizer] = []

    @MainActor
    private final class PopWatcher: NSObject {
        static let shared = PopWatcher()
        @objc func changed(_ recognizer: UIGestureRecognizer) {
            if recognizer.state == .began { EdgeSwipeProbe.count("popBegan") }
        }
    }

    /// Follows `recognizer` (a web page's own edge swipe) as `name`: how many began, ended and were
    /// cancelled (`nameBegan`, `nameEnded`, `nameCancelled`), and at its end how far it went and
    /// how fast (`nameDX`, `nameVX`), the phase of the touch (`nameTouch`) and the other recognizers
    /// that had begun on the same touch (`nameOthers`), once per recognizer.
    public static func watchStates(_ recognizer: UIGestureRecognizer, as name: String) {
        guard enabled, StateWatcher.shared.names[ObjectIdentifier(recognizer)] == nil else { return }
        StateWatcher.shared.names[ObjectIdentifier(recognizer)] = name
        recognizer.addTarget(StateWatcher.shared, action: #selector(StateWatcher.changed(_:)))
    }

    /// Notes the touch that went down on a watched view (`observeTouches`).
    private static weak var lastTouch: UITouch?

    /// Notes each touch that goes down on `view` (once per view) with a recognizer that fails at
    /// once: it never recognizes, delays or cancels touches.
    public static func observeTouches(on view: UIView) {
        guard enabled, !(view.gestureRecognizers ?? []).contains(where: { $0 is TouchNoter }) else { return }
        view.addGestureRecognizer(TouchNoter())
    }

    private final class TouchNoter: UIGestureRecognizer {
        init() {
            super.init(target: nil, action: nil)
            cancelsTouchesInView = false
            delaysTouchesBegan = false
            delaysTouchesEnded = false
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            EdgeSwipeProbe.lastTouch = touches.first
            state = .failed
        }
    }

    @MainActor
    private final class StateWatcher: NSObject {
        static let shared = StateWatcher()
        var names: [ObjectIdentifier: String] = [:]
        private var others: [ObjectIdentifier: String] = [:]

        @objc func changed(_ recognizer: UIGestureRecognizer) {
            guard let name = names[ObjectIdentifier(recognizer)] else { return }
            let id = ObjectIdentifier(recognizer)
            switch recognizer.state {
            case .began:
                EdgeSwipeProbe.count("\(name)Began")
                others[id] = active(besides: recognizer)
            case .changed:
                others[id] = active(besides: recognizer)
            case .ended, .cancelled:
                if let pan = recognizer as? UIPanGestureRecognizer, let view = recognizer.view {
                    EdgeSwipeProbe.set("\(name)DX", "\(Int(pan.translation(in: view).x.rounded()))")
                    EdgeSwipeProbe.set("\(name)VX", "\(Int(pan.velocity(in: view).x.rounded()))")
                }
                EdgeSwipeProbe.set("\(name)Touch", EdgeSwipeProbe.lastTouch.map { "\($0.phase.rawValue)" } ?? "gone")
                EdgeSwipeProbe.set("\(name)Others", others[id].flatMap { $0.isEmpty ? nil : $0 } ?? "none")
                EdgeSwipeProbe.count(recognizer.state == .ended ? "\(name)Ended" : "\(name)Cancelled")
            default:
                break
            }
        }

        /// The other recognizers on the noted touch that have begun, by class and view class.
        private func active(besides recognizer: UIGestureRecognizer) -> String {
            let running: [UIGestureRecognizer.State] = [.began, .changed, .ended]
            return (EdgeSwipeProbe.lastTouch?.gestureRecognizers ?? [])
                .filter { $0 !== recognizer && running.contains($0.state) }
                .map { "\(type(of: $0))@\($0.view.map { "\(type(of: $0))" } ?? "nil")" }
                .joined(separator: ",")
                .replacingOccurrences(of: " ", with: "")
        }
    }

    /// The probe in `window` (once).
    public static func install(in window: UIWindow?) {
        guard enabled, let window else { return }
        if let probe, probe.window === window { return }
        let view = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        view.isAccessibilityElement = true
        view.accessibilityIdentifier = "edge.probe"
        view.accessibilityLabel = "Edge probe"
        view.accessibilityTraits = .staticText
        view.accessibilityValue = line
        view.isUserInteractionEnabled = false
        window.addSubview(view)
        probe = view
    }
}
#endif
